// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:flutter_agent_harness/flutter_agent_harness.dart';

import 'idb_drive_sync_store.dart';

/// Web: the IndexedDB compare-and-swap store (browser `drive_store.js`).
DriveSyncStore webDriveSyncStore() => IdbDriveSyncStore();
