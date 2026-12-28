// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// Web bridge: the same-origin `localStorage` key the signed-in host page
/// writes before navigating to the agent shell (issue #2391). gh-2719 adds
/// the A1 credential-acquisition call: an adopted account whose access
/// token expired or was rejected pulls a fresh one from the host's
/// persisted session — the host stays the single refresh-token owner and
/// the harness never writes host keys (the gh-2683 write-back is gone).
///
/// `dart:html` matches the legacy popup receiver (`auth_loopback_web.dart`);
/// the package:web migration of that file covers this one too.
// ignore_for_file: avoid_web_libraries_in_flutter, deprecated_member_use
library;

import 'dart:html' as html;

import 'host_session_bridge.dart';

/// The platform [HostSessionBridge]: browser localStorage, same origin.
HostSessionBridge platformHostSessionBridge = _WebBridge();

final class _WebBridge implements HostSessionBridge {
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
    // forms, decodes the JWT `exp` and answers null for an expired token
    // (the host has not rotated yet; the harness must not take a
    // credential it would immediately have to reject). E7: a blocked or
    // absent answer is a miss, never an error.
    String? raw;
    try {
      raw = html.window.localStorage[accessKey];
    } on Object {
      return null;
    }
    return parseHostAccessToken(raw);
  }
}
