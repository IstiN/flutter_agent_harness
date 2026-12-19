// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// AppLog sinks for the harness's process-level notice callbacks. Kept
/// separate from AgentService's already-large session wiring; constructors
/// install these same callbacks through one-line delegates.
library;

import 'package:fa/services/app_log.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';

/// gh-1409: pin notices (budget drops, lifecycle changes, AC3 repairs).
void wireOperativePinNotice() {
  operativePinNotice = (notice) => AppLog.i('skills', notice);
}

/// issue #638: text-only image drops use the same AppLog surface as caps.
void wireTextOnlyImageDropNotice() {
  textOnlyImageDropNotice = (dropped) {
    AppLog.i('images', '$dropped image(s) dropped — model declared text-only');
  };
}

/// issue #647: delivery SLO stages land in logs/app.log.
void wireDeliverySloNotice() {
  deliverySloSink = (line) => AppLog.i('slo', line);
}
