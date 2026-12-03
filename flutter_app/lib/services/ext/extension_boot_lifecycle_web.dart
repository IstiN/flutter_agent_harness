// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// Web build of the unload hook: best-effort `unload()` on pagehide (the
/// browser never delivers a cleaner shutdown; a reload replays the
/// registrations from scratch anyway, gh-2608 E5).
library;

// ignore: deprecated_member_use
import 'dart:html' as html;

import 'dart:async';

/// Registers [unload] on page shutdown.
void attachExtensionUnloadHook(Future<void> Function() unload) {
  html.window.onPageHide.listen((_) => unawaited(unload()));
}
