// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:convert';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';

import 'panel_registry.dart';

/// Persists panel geometry per app id (gh-2620 AC7) as
/// `panels_state.json` in the service env — account-scoped, so switching
/// accounts never leaks geometry across identities (AC9).
class PanelStore {
  PanelStore(this._env);

  final ExecutionEnv _env;

  static const String _path = 'panels_state.json';

  Future<Map<String, PanelGeometry>> load() async {
    try {
      final raw = await _env.readTextFile(_path);
      if (raw.isErr) return {};
      final decoded = jsonDecode(raw.valueOrNull!);
      if (decoded is! Map<String, Object?>) return {};
      return decoded.map(
        (key, value) => MapEntry(
          key,
          value is Map<String, Object?>
              ? PanelGeometry.fromJson(value)
              : PanelGeometry(
                  dock: PanelDock.left,
                  width: panelDefaultWidth,
                  collapsed: false,
                ),
        ),
      );
    } on Object {
      return {};
    }
  }

  Future<void> save(Map<String, PanelGeometry> geometry) async {
    final encoded = {
      for (final entry in geometry.entries) entry.key: entry.value.toJson(),
    };
    await _env.writeFile(_path, jsonEncode(encoded));
  }
}
