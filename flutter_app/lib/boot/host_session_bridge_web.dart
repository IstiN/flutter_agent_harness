// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// Web bridge: the same-origin `localStorage` key the signed-in host page
/// writes before navigating to the agent shell (issue #2391). gh-2719 adds
/// the A1 credential-acquisition call: an adopted account whose access
/// token expired or was rejected pulls a fresh one from the host's
/// persisted session.
///
/// gh-2719 follow-up (AIN incident 2026-12-29): the host app is a separate
/// page (`/app/`) that is not loaded while the agent shell is open, so
/// nobody rotated the single-use refresh pair and the 24h access token
/// expired into a dead end. [freshAccessToken] now performs the host's own
/// refresh through [HostSessionRefresher] — same storage keys, same
/// write-back of the rotated pair, one re-read retry when another tab beat
/// us to it — and still answers null (→ `sessionExpired`) on any miss.
///
/// `dart:html` matches the legacy popup receiver (`auth_loopback_web.dart`);
/// the package:web migration of that file covers this one too.
// ignore_for_file: avoid_web_libraries_in_flutter, deprecated_member_use
library;

import 'dart:convert';

import 'dart:html' as html;

import 'package:fa/services/product_config_loader.dart';
import 'package:http/http.dart' as http;

import 'host_session_bridge.dart';
import 'host_session_refresh.dart';

/// The platform [HostSessionBridge]: browser localStorage, same origin.
HostSessionBridge platformHostSessionBridge = _WebBridge();

final class _WebBridge implements HostSessionBridge {
  http.Client? _client;

  @override
  String? read(String key) {
    try {
      return html.window.localStorage[key];
    } on Object {
      // Blocked/unavailable storage is "no session" (E7), never an error.
      return null;
    }
  }

  @override
  Future<HostAccessToken?> freshAccessToken(String accessKey) async {
    // The host is a Flutter web app persisting via shared_preferences
    // (jsonEncode(value) quoting) — parseHostAccessToken tolerates both
    // forms and answers null for an expired token. When it IS expired the
    // bridge rotates the host's pair itself (the cabinet page is not
    // loaded on /agent/); without a refresh seam the answer stays null —
    // a miss, never a throw (E7).
    final stored = parseHostAccessToken(read(accessKey));
    if (stored != null) return stored;
    final refresher = _refresher(accessKey);
    if (refresher == null) return null;
    return refresher.freshAccessToken();
  }

  HostSessionRefresher? _refresher(String accessKey) {
    final config = loadInjectedProductConfig();
    final adopt = config.hostConnection?.sessionAdopt;
    final authBase = config.authEndpoint;
    if (adopt == null || authBase == null) return null;
    return HostSessionRefresher(
      accessKey: accessKey,
      refreshKey: adopt.refreshKey,
      authBaseUrl: authBase,
      read: read,
      // shared_preferences on web persists each value as jsonEncode(value)
      // — the quoted form the host app reads back on its next boot.
      write: (key, value) {
        try {
          html.window.localStorage[key] = jsonEncode(value);
        } on Object {
          // Quota/blocked storage: the pair stays as it was (the host still
          // owns the old token) — a failed write is a miss, not a crash.
        }
      },
      client: _client ??= http.Client(),
    );
  }
}
