// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// Page-unload teardown hook for the web extension runtime (gh-2608): the
/// web twin listens on `window.onPageHide` (best-effort — a reload
/// replays registrations from scratch anyway, E5) and skips the teardown
/// when the pagehide is a bfcache entry (`persisted` — the app survives
/// the Back-restore); off web there is no page lifecycle and the stub is
/// a no-op. Conditional import (the app's `web_worker_ext_runtime`
/// pattern).
library;

export 'extension_boot_lifecycle_stub.dart'
    if (dart.library.html) 'extension_boot_lifecycle_web.dart';
