// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:convert';

import 'package:flutter/widgets.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';

/// The app-wide trajectory capture preference. The product supplies
/// [defaultEnabled]; an explicit user toggle persists [enabled] as an
/// override at `trajectory_settings.json` under the sandbox root.
///
/// Disabling capture never deletes session files, request blobs, or any
/// other existing data. It only stops new trajectory projection/capture.
class TrajectorySettingsStore extends ChangeNotifier {
  TrajectorySettingsStore(this._env, {this.defaultEnabled = true});

  static const fileName = 'trajectory_settings.json';
  static const _version = 1;

  final ExecutionEnv _env;

  /// The stock/product default used until the user makes an explicit choice.
  final bool defaultEnabled;

  bool? _override;

  /// The effective preference: persistent user override, then product default.
  bool get enabled => _override ?? defaultEnabled;

  /// The explicit user choice, exposed for focused regression tests.
  bool? get userOverride => _override;

  Future<void> load() async {
    try {
      final text = (await _env.readTextFile(
        '${_env.cwd}/$fileName',
      )).valueOrNull;
      if (text == null) return;
      final decoded = jsonDecode(text);
      if (decoded is! Map<String, dynamic> ||
          decoded['version'] != _version ||
          decoded['enabled'] is! bool) {
        return;
      }
      final enabled = decoded['enabled'] as bool;
      if (_override == enabled) return;
      _override = enabled;
      notifyListeners();
    } on Object {
      // Missing/corrupt/incompatible settings retain the product default.
    }
  }

  /// Sets and persists the explicit user choice. Existing trajectory data is
  /// deliberately left untouched, regardless of [enabled].
  Future<void> setEnabled(bool enabled) async {
    if (_override == enabled) return;
    _override = enabled;
    notifyListeners();
    try {
      await _env.writeFile(
        '${_env.cwd}/$fileName',
        jsonEncode({'version': _version, 'enabled': enabled}),
      );
    } on Object {
      // A storage failure must not break the Settings UI or live capture gate.
    }
  }
}

/// Shares the boot-loaded preference with Settings, chat chrome, and service
/// factories without threading a second env-backed store through every route.
class TrajectorySettingsScope
    extends InheritedNotifier<TrajectorySettingsStore> {
  const TrajectorySettingsScope({
    super.key,
    required TrajectorySettingsStore store,
    required super.child,
  }) : super(notifier: store);

  static TrajectorySettingsStore? maybeOf(BuildContext context) => context
      .dependOnInheritedWidgetOfExactType<TrajectorySettingsScope>()
      ?.notifier;
}
