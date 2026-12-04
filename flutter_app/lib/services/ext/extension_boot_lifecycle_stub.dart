// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// Non-web build of the unload hook: no page lifecycle to attach to.
library;

/// Registers [unload] on page shutdown; a no-op off web.
void attachExtensionUnloadHook(Future<void> Function() unload) {}
