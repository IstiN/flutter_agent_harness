// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

// The hosted on-device model cache verification helpers (gh-2466 rework
// loc split): a library imported by `settings.dart` (gh-1232 god-file
// ceiling — the sweep's extractions live here so the host file stays
// under the loc gate). Extension members resolve via the facade's
// import, so the callers in `settings.dart` are unchanged.
import 'dart:async';

import 'package:fa/l10n/l10n_ext.dart';

import 'package:fa/transformers_js/transformers_js_service.dart';
import 'package:fa/transformers_js/transformers_js_types.dart';
import 'package:fa/webllm/webllm_service.dart';
import 'package:fa/webllm/webllm_types.dart';

import 'settings.dart';

/// Internal: shared across the settings facade files.
/// Cache verification helpers of [AgentSettingsFormState] for the
/// on-device WebLLM / transformers.js presets.
extension WebLlmCacheHelpers on AgentSettingsFormState {
/// Internal: shared across the settings facade files.
  /// Falls the pre-selected WebLLM model back to the default preset when its
  /// weights were deleted from the cache meanwhile. An engine that cannot
  /// answer (unavailable platform, blocked storage) leaves the selection
  /// untouched — "unknown" must not cry "removed".
  Future<void> verifyWebLlmCache(WebLlmModelPreset preset) async {
    final engine = widget.webLlmEngine ?? createWebLlmService();
    if (!engine.isAvailable) return;
    WebLlmCacheInfo? info;
    try {
      info = await engine.modelCacheInfo(preset.id);
    } on Object {
      return;
    }
    if (info == null || info.cached) return;
    if (!mounted) return;
    // The user moved on while the query ran — don't yank their selection.
    if (selection != ProviderPreset.webllm || webllmModel.id != preset.id) {
      return;
    }
    formSetState(() {
      webllmModel = webLlmModelPresets.first;
      staleModelNote = context.l10n.settingsStaleModelCache(
        preset.displayName,
      );
    });
  }

/// Internal: shared across the settings facade files.
  /// The transformers.js variant of [verifyWebLlmCache].
  Future<void> verifyTransformersJsCache(
    TransformersJsModelPreset preset,
  ) async {
    final engine = widget.transformersJsEngine ?? createTransformersJsService();
    if (!engine.isAvailable) return;
    TransformersJsCacheInfo? info;
    try {
      info = await engine.modelCacheInfo(preset.id);
    } on Object {
      return;
    }
    if (info == null || info.cached) return;
    if (!mounted) return;
    if (selection != ProviderPreset.transformersJs ||
        transformersJsModel.id != preset.id) {
      return;
    }
    formSetState(() {
      transformersJsModel = transformersJsModelPresets.first;
      staleModelNote = context.l10n.settingsStaleModelCache(
        preset.displayName,
      );
    });
  }
}
