// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// Web build of the unload hook: best-effort `unload()` on pagehide (the
/// browser never delivers a cleaner shutdown; a reload replays the
/// registrations from scratch anyway, gh-2608 E5). A persisted pagehide —
/// the page entering the back/forward cache — is NOT a teardown: the
/// browser keeps the Dart app alive and restores it on Back without a
/// reboot, so unloading there would brick the restored app (disposed
/// engines, unregistered drive providers, no reload path).
library;

// ignore: deprecated_member_use
import 'dart:html' as html;

import 'dart:async';

/// Registers [unload] on page shutdown.
void attachExtensionUnloadHook(Future<void> Function() unload) {
  html.window.onPageHide.listen((event) {
    // `persisted` is the bfcache signal: true = the page may be restored
    // on Back (keep everything alive — the review-thread regression);
    // false/null = a real navigation away / reload (tear down). A
    // non-PageTransitionEvent pagehide carries no signal and tears down.
    final persisted = event is html.PageTransitionEvent
        ? event.persisted
        : null;
    if (persisted ?? false) return;
    unawaited(unload());
  });
}
