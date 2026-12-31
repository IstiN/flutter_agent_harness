// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:fa/apps/app_storage.dart';
import 'package:fa/services/app_log.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:js_widget_runtime/js_widget_runtime.dart';

/// [WidgetFileReader] over the app's [ExecutionEnv] behind
/// `JsAppEngine._assembleEntryJs`: every assembler path is env-relative
/// under the app dir, lexically normalized and CLAMPED to it (gh-1614
/// AC4) — a path arriving from user storage (`jsr.include('../…')`, a
/// manifest `files` entry, a relative import) cannot resolve outside the
/// app namespace; refused paths answer as ordinary missing files, never
/// with the escaped content. The manifest namespace always names the
/// entry `widget.js` ([WidgetManifest.mainJsPath]) while the engine may
/// boot a different entry (`entryFile` — a live-tile entry), so that one
/// path is redirected to the real entry file; every other in-namespace
/// path maps 1:1.
///
/// Extracted from `js_app_engine.dart` (gh-2874 loc lens: the engine
/// library's aggregate-parts guard) — self-contained, it touches no
/// engine-private state.
class AppWidgetFileReader implements WidgetFileReader {
  AppWidgetFileReader(this._env, {required this.dir, required this.entryFile});

  final ExecutionEnv _env;

  /// Env-relative app directory (`apps/<id>` or a session override).
  final String dir;

  /// The entry file inside [dir] the engine boots.
  final String entryFile;

  /// Normalizes [path] (both separators, `.`/`..` resolved lexically) and
  /// returns it only when it still resolves inside [dir]; null otherwise.
  String? _clamp(String path) {
    final isAbsolute = path.startsWith('/');
    final out = <String>[];
    for (final segment in path.replaceAll('\\', '/').split('/')) {
      if (segment.isEmpty || segment == '.') continue;
      if (segment == '..') {
        if (out.isEmpty) return null; // escapes above the env root
        out.removeLast();
        continue;
      }
      out.add(segment);
    }
    final normalized = isAbsolute ? '/${out.join('/')}' : out.join('/');
    final prefix = '$dir/';
    if (normalized == dir || normalized.startsWith(prefix)) return normalized;
    return null;
  }

  /// The clamped path with the manifest-entry redirect applied, or null
  /// when [path] must be refused.
  String? _map(String path) {
    final normalized = _clamp(path);
    if (normalized == null) {
      AppLog.i('apps', 'refused path outside $dir: $path');
      return null;
    }
    final entryAlias = '$dir/${AppStorage.defaultEntry}';
    if (normalized == entryAlias && entryFile != AppStorage.defaultEntry) {
      return '$dir/$entryFile';
    }
    return normalized;
  }

  @override
  Future<String?> readString(String path) async {
    final mapped = _map(path);
    if (mapped == null) return null;
    return (await _env.readTextFile(mapped)).valueOrNull;
  }

  @override
  Future<bool> exists(String path) async {
    final mapped = _map(path);
    if (mapped == null) return false;
    return (await _env.exists(mapped)).valueOrNull ?? false;
  }
}
