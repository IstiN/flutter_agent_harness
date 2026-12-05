// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

// The platform-selected [DriveSyncStore] constructor: the IndexedDB store
// on browsers, the in-memory store on the VM/desktop/mobile (the wiring's
// tests inject their own). The js_interop store must never compile into a
// non-web target — this conditional import keeps it web-only.
export 'drive_sync_store_platform_stub.dart'
    if (dart.library.js_interop) 'drive_sync_store_platform_web.dart';
