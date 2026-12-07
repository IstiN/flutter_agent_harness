// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';
import 'dart:convert';
import 'dart:html' as html;

import 'package:fa/services/aiin_web_auth.dart';

typedef MapStringPair = (Map<String, String?>, String type);

html.WindowBase? _aiinOAuthPopup;

/// Opens a blank NAMED popup synchronously — this MUST run inside the tap
/// handler: after any `await` the browser loses the user-gesture context
/// and silently blocks `window.open`. The coordinator navigates the blank
/// popup to the authorization URL once the server-side initiate resolves.
///
/// Returns false when the browser blocked the popup (`window.open` null).
bool openAiinOAuthPopup() {
  _aiinOAuthPopup?.close();
  // dart:html types open() non-nullable, but a popup blocker still yields
  // null at runtime — go through dynamic to keep the runtime check.
  final dynamic popup = html.window.open(
    'about:blank',
    'aiin_oauth',
    'width=520,height=720,scrollbars=yes,resizable=yes',
  );
  if (popup == null) return false;
  _aiinOAuthPopup = popup as html.WindowBase;
  // Paint the blank document right away — an unpainted about:blank popup
  // is a white window for the whole initiate round-trip.
  try {
    final doc = (popup as html.Window).document as html.HtmlDocument;
    final body = doc.body;
    if (body != null) {
      body.style.background = '#101418';
      final note = doc.createElement('div') as html.HtmlElement;
      note.style
        ..height = '100vh'
        ..display = 'flex'
        ..alignItems = 'center'
        ..justifyContent = 'center'
        ..color = '#e8eaed'
        ..fontFamily = '-apple-system, system-ui, sans-serif'
        ..fontSize = '15px';
      note.text = 'Opening the AIIN sign-in…';
      body.children.add(note);
    }
  } on Object {
    // Cross-origin or closed already — navigation below still applies.
  }
  return true;
}

/// Navigates the blank popup to [url] (same-origin about:blank → auth page).
void navigateAiinOAuthPopup(String url) {
  try {
    _aiinOAuthPopup?.location.href = url;
  } on Object {
    // The popup was closed by the user before the initiate resolved.
  }
}

/// Closes the AIIN OAuth popup, if any.
void closeAiinOAuthPopup() {
  try {
    _aiinOAuthPopup?.close();
  } on Object {
    // Ignore cross-origin or already-closed errors.
  }
  _aiinOAuthPopup = null;
}

/// Extracts `{type, code, state, error}` from a postMessage/BroadcastChannel
/// payload (JS objects arrive as native objects in dart2js, not Dart Maps).
MapStringPair? _decodePayload(Object? data) {
  if (data == null) return null;
  String type;
  String? code;
  String? state;
  String? error;
  try {
    final dynamic js = data;
    type = js['type'] as String? ?? '';
    code = js['code'] as String?;
    state = js['state'] as String?;
    error = js['error'] as String?;
  } on Object {
    return null;
  }
  return ({'code': code, 'state': state, 'error': error}, type);
}

/// Routes a delivered payload into the coordinator.
void _completeFromData(Object? data) {
  final decoded = _decodePayload(data);
  if (decoded == null) return;
  final (payload, type) = decoded;
  if (type != 'aiin_oauth_code') return;
  AiinWebAuthCoordinator.instance.complete(
    code: payload['code'],
    state: payload['state'],
  );
}

/// Starts the localStorage fallback poll (older browsers where neither
/// postMessage nor BroadcastChannel survives the redirect).
Timer _startStoragePolling() {
  void check() {
    try {
      final raw = html.window.localStorage['aiin_oauth_code'];
      if (raw == null || raw.isEmpty) return;
      html.window.localStorage.remove('aiin_oauth_code');
      final dynamic decoded = jsonDecode(raw);
      if (decoded is! Map || decoded['type'] != 'aiin_oauth_code') return;
      final ts = decoded['ts'];
      if (ts is num) {
        final ageMs = DateTime.now().millisecondsSinceEpoch - ts.toInt();
        if (ageMs < 0 || ageMs > 90 * 1000) return;
      }
      AiinWebAuthCoordinator.instance.complete(
        code: decoded['code'] as String?,
        state: decoded['state'] as String?,
      );
    } on Object {
      // Ignore parsing or storage-access errors.
    }
  }

  final timer = Timer.periodic(
    const Duration(milliseconds: 500),
    (_) => check(),
  );
  check();
  return timer;
}

bool _linksAttached = false;

/// Listens for the authorization code delivered by the callback page:
/// postMessage (Chrome/Firefox), BroadcastChannel (Safari fallback), or
/// localStorage polling (older browsers). Idempotent.
void attachAiinOAuthLinks() {
  if (_linksAttached) return;
  _linksAttached = true;
  String? callbackOrigin;
  try {
    callbackOrigin = Uri.parse(
      AiinWebAuthCoordinator.instance.callbackUrl,
    ).origin;
  } on Object {
    // An invalid injected callback cannot authorize a message sender.
  }
  html.window.onMessage.listen((event) {
    if (!acceptsAiinOAuthMessageOrigin(
      event.origin,
      html.window.location.origin,
      callbackOrigin: callbackOrigin,
    )) {
      return;
    }
    _completeFromData(event.data);
  });
  try {
    final channel = html.BroadcastChannel('aiin_oauth');
    channel.onMessage.listen((event) => _completeFromData(event.data));
  } on Object {
    // Very old browsers; the other two paths cover them.
  }
  _startStoragePolling();
}
