// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

// gh-2608 review follow-up: the pagehide teardown hook must NOT unload on
// a bfcache entry. `pagehide` also fires when the page enters the
// back/forward cache (`persisted == true`) — the browser keeps the Dart
// app alive in memory and restores it on Back WITHOUT a reboot, so a
// teardown there bricks the restored app (every engine disposed, every
// drive provider unregistered, and nothing reloads: a bfcache restore is
// not a reload, so E5's "registrations replay from scratch" never runs).
// Only a real navigation away / reload (`persisted == false`) tears down.
//
// Runs on the CHROME platform only (dart:html events; the conditional
// import resolves the web twin):
//   flutter test test/web --platform chrome
// Executed by the office-addin workflow's chrome job and ci.yml's web
// shard (PR path filter flutter_app/** covers this file); the default VM
// suite skips it via @TestOn('browser').
@TestOn('browser')
library;

import 'dart:html' as html;

import 'package:fa/services/ext/extension_boot_lifecycle.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'pagehide teardown skips a bfcache entry (persisted) — gh-2608 review',
    () {
      var unloads = 0;
      attachExtensionUnloadHook(() async {
        unloads++;
      });

      // bfcache entry: the app stays alive and is restored on Back —
      // teardown here is the regression (extensions dead after restore).
      html.window.dispatchEvent(
        html.PageTransitionEvent('pagehide', {'persisted': true}),
      );
      expect(
        unloads,
        0,
        reason: 'persisted pagehide (bfcache entry) must not tear down',
      );

      // A real navigation away / reload tears down (best-effort; a reload
      // replays the registrations from scratch anyway — E5).
      html.window.dispatchEvent(html.PageTransitionEvent('pagehide'));
      expect(unloads, 1, reason: 'non-persisted pagehide tears down');
    },
  );

  test('hook is per-registration: a second attach does not double-unload', () {
    var unloads = 0;
    attachExtensionUnloadHook(() async {
      unloads++;
    });
    attachExtensionUnloadHook(() async {
      unloads++;
    });
    html.window.dispatchEvent(html.PageTransitionEvent('pagehide'));
    expect(unloads, 2, reason: 'each registration fires once per event');
  });
}
