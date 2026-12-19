// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:web/web.dart' as web;

const _key = 'fah.driveLeaseTabBootId';

/// Stable per-tab boot id across page reloads (sessionStorage scoped).
String driveLeaseBootId() {
  try {
    final existing = web.window.sessionStorage.getItem(_key);
    if (existing != null && existing.isNotEmpty) return existing;
    final fresh = FileSessionLeaseStore.newBootId();
    web.window.sessionStorage.setItem(_key, fresh);
    return fresh;
  } on Object {
    // Storage disabled: fall back to a fresh process-lifetime id.
    return FileSessionLeaseStore.newBootId();
  }
}
