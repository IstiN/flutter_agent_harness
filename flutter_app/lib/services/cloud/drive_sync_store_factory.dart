// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:flutter/foundation.dart' show kIsWeb;

import 'package:flutter_agent_harness/flutter_agent_harness.dart';

import 'drive_sync_store_platform.dart';

/// The process-default [DriveSyncStore] for the gh-2631 wiring: IndexedDB
/// (the `drive_store.js` CAS envelope) on web, the in-memory store
/// elsewhere. Tests inject their own factory — this default exists so the
/// wiring never imports the js_interop store on the VM.
DriveSyncStore defaultDriveSyncStore() =>
    kIsWeb ? webDriveSyncStore() : MemoryDriveSyncStore();
