// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// Web bridge: the same-origin `localStorage` key the signed-in host page
/// writes before navigating to the agent shell (issue #2391). gh-2683 adds
/// the write path: an adopted host session receives the rotated token pair
/// back after every refresh, so the host's own `/api/auth/refresh` never
/// sees a stale refresh token.
///
/// `dart:html` matches the legacy popup receiver (`auth_loopback_web.dart`);
/// the package:web migration of that file covers this one too.
// ignore_for_file: avoid_web_libraries_in_flutter, deprecated_member_use
library;

import 'dart:convert';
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
  void write({
    required String accessKey,
    required String refreshKey,
    required String access,
    required String refresh,
  }) {
    try {
      // The host is a Flutter web app persisting via shared_preferences,
      // which stores jsonEncode(value) — the same JSON quoting the read
      // path tolerates. Match that format so the host's own reader parses
      // the rotated pair.
      html.window.localStorage[accessKey] = jsonEncode(access);
      html.window.localStorage[refreshKey] = jsonEncode(refresh);
    } on Object {
      // Blocked/unavailable storage: the wallet copy still owns the
      // rotation; the write is best-effort by contract.
    }
  }
}
