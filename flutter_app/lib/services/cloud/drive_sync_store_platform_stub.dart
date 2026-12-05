// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:flutter_agent_harness/flutter_agent_harness.dart';

/// Non-web stub of the platform store seam: the in-memory store.
DriveSyncStore webDriveSyncStore() => MemoryDriveSyncStore();
