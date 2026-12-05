// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// gh-2620 dock-panels host seam behind `jsr.fa.panels.*`, extracted from
/// `js_app_engine.dart` (the app loc gate counts the engine library group;
/// this glue is engine-adjacent, not engine core).
///
/// The shell installs the [FaPanelsHost] only where a panel-capable wide
/// shell is running; it receives the CALLING app's id (I5: an app may
/// dock only its own content) plus the bridge method and args.
/// `panels.post` / `panels.onMessage` ride the same seam — the host
/// routes inter-panel messages and stamps the real sender (a `from` can
/// never be spoofed).
library;

/// gh-2620 dock-panels host seam behind `jsr.fa.panels.*`.
typedef FaPanelsHost =
    Future<Map<String, Object?>> Function(
      String appId, {
      required String method,
      required Map<String, Object?> args,
    });

/// Resolves one `jsr.fa.panels.*` bridge call (open/close/dock/isOpen/
/// post/onMessage — and any unknown panels method) against the caller's
/// `panels` permission and the installed [host] seam. Positional so the
/// engine's fallback router stays a two-line call. [appName] builds the
/// standard denial message; [appId] is the CALLING app's own id (I5: an
/// app may dock only its own content).
Future<Object?> resolveFaPanelsCall(
  String method,
  Map<String, Object?> args,
  FaPanelsHost? host,
  bool panelsGranted,
  String appName,
  String appId,
) async {
  if (!panelsGranted) {
    throw StateError(
      'panels permission is disabled for "$appName" '
      '(enable it in the app permissions)',
    );
  }
  if (host == null) {
    throw StateError('panels bridge is not available on this host');
  }
  return host(appId, method: method, args: args);
}

/// The `jsr.fa.panels.*` bootstrap block, spliced into the engine's
/// bootstrap script (dock panels + inter-panel messaging, both gated on
/// the `panels` manifest flag). The host installs the bridge only where a
/// panel-capable shell is running; an app may ever only dock its own
/// content (the host receives the caller id).
/// open({side: 'left'|'right'}), dock({side}), close(), isOpen().
const String jsPanelsBootstrapJs = r'''
// Dock panels (gh-2620), gated on the `panels` manifest flag. The host
// installs the bridge only where a panel-capable shell is running; an
// app may ever only dock its own content (the host receives the caller
// id). open({side: 'left'|'right'}), dock({side}), close(), isOpen().
jsr.fa.panels = {
  open: function(args) { return jsr.fa.call('panels.open', args); },
  close: function() { return jsr.fa.call('panels.close', {}); },
  dock: function(args) { return jsr.fa.call('panels.dock', args); },
  isOpen: function() { return jsr.fa.call('panels.isOpen', {}); },
};

// Inter-panel messaging (gh-2620 AC10/AC11): post({to, type, payload})
// resolves {delivered[, backpressured]} or a typed {'__error': code}
// (target-not-open / payload-too-large / invalid-argument). The HOST
// stamps the real sender — a `from` can never be spoofed — and delivers
// {from, type, payload} envelopes through the reserved 'panels.message'
// event to the handler registered via onMessage(fn). The receiving app's
// manifest `acceptsFrom` gates who may address it (undeclared senders
// are dropped host-side with a log); payloads are JSON data ≤ 64 KiB
// (I6: data, never code).
jsr._panelsMessageFn = null;
jsr.fa.panels.post = function(message) {
  message = message || {};
  return jsr.fa.call('panels.post', {
    to: message.to,
    type: message.type,
    payload: message.payload === undefined ? null : message.payload,
  });
};
jsr.fa.panels.onMessage = function(handler) {
  jsr._panelsMessageFn = (typeof handler === 'function') ? handler : null;
  return jsr.fa.call('panels.onMessage', {registered: jsr._panelsMessageFn !== null});
};
jsr._dispatchPanelMessage = function(envelope) {
  var handler = jsr._panelsMessageFn;
  if (!handler) return;
  try { handler(envelope); } catch (e) { console.error('jsr.fa.panels.onMessage: ' + e); }
};

// Intercept the reserved 'panels.message' event BEFORE the app's own
// onEvent handler sees it (the engine's dispatch wrapper wraps this one,
// so llm.delta / back keep their original precedence — the reserved ids
// are disjoint from the app-visible ones).
(function() {
  var baseOnEvent = jsr.onEvent;
  jsr.onEvent = function(fn) {
    var wrapped = function(actionId, payload) {
      if (actionId === 'panels.message') {
        jsr._dispatchPanelMessage(payload);
        return;
      }
      fn(actionId, payload);
    };
    return baseOnEvent(wrapped);
  };
})();
''';
