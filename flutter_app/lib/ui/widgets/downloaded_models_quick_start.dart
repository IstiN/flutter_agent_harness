// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';

import 'package:fa/l10n/l10n_ext.dart';
import 'package:flutter/material.dart';

import 'package:fa/services/agent_service.dart';
import 'package:fa/transformers_js/transformers_js_service.dart';
import 'package:fa/transformers_js/transformers_js_types.dart';
import 'package:fa/ui/widgets/product_brand.dart' show ProductConfigScope;
import 'package:fa/webllm/webllm_service.dart';
import 'package:fa/webllm/webllm_types.dart';

/// Which on-device engine a quick-start row belongs to.
enum _QuickStartKind { webllm, transformersJs }

/// One row in the quick-start section: a model whose weights are already on
/// this device/browser, ready to load without a download.
final class _QuickStartEntry {
  const _QuickStartEntry({
    required this.kind,
    required this.preset,
    required this.title,
    required this.sizeLabel,
    this.bytes,
  });

  final _QuickStartKind kind;

  /// The model preset (`WebLlmModelPreset` /
  /// `TransformersJsModelPreset`, matched by [kind]).
  final Object preset;

  /// Row title (the preset's display name).
  final String title;

  /// Approximate download size, shown when no exact byte count is known.
  final String sizeLabel;

  /// Exact cached/installed byte count when cheaply known.
  final int? bytes;
}

/// The "Downloaded models" section on the setup screen: one row per
/// on-device model whose weights are already cached/installed here (WebLLM
/// and transformers.js CacheStorage on web), each with a one-tap "Use"
/// action that loads the model (no download, no API key) and connects
/// straight away.
///
/// The section is hidden while the scan runs and when nothing is downloaded
/// — first-run users never see it. The scan only queries cache state; it
/// never loads a model into the (singleton) engines, so the engines stay
/// cold until a "Use" tap warms exactly the picked model (which the later
/// chat stream function then reuses).
class DownloadedModelsQuickStart extends StatefulWidget {
  const DownloadedModelsQuickStart({
    super.key,
    required this.onConnect,
    this.webLlmEngine,
    this.transformersJsEngine,
    this.isWeb,
  });

  /// Called with the assembled [AgentConfig] after the picked model loaded.
  /// Throw to surface an error in the section; return normally on success.
  final Future<void> Function(AgentConfig config) onConnect;

  /// Engine overrides for tests; default to the platform singletons.
  final WebLlmEngineApi? webLlmEngine;
  final TransformersJsEngineApi? transformersJsEngine;

  /// Platform override for tests.
  final bool? isWeb;

  @override
  State<DownloadedModelsQuickStart> createState() =>
      _DownloadedModelsQuickStartState();
}

class _DownloadedModelsQuickStartState
    extends State<DownloadedModelsQuickStart> {
  late final WebLlmEngineApi _webLlm =
      widget.webLlmEngine ?? createWebLlmService();
  late final TransformersJsEngineApi _transformersJs =
      widget.transformersJsEngine ?? createTransformersJsService();

  /// Rows from the last scan; `null` while the scan runs (section hidden).
  List<_QuickStartEntry>? _entries;

  bool _busy = false;
  double? _loadFraction;
  String? _loadStatus;
  String? _error;

  @override
  void initState() {
    super.initState();
  }

  @override
  void dispose() {
    super.dispose();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_scanStarted) return;
    _scanStarted = true;
    // The product flag gate (gh-2556): a branded build with on-device
    // models hidden never scans — the section stays empty for good.
    if (ProductConfigScope.of(context).onDeviceModelsEnabled) {
      unawaited(_scan());
    }
  }

  /// The one-shot guard for [didChangeDependencies]' scan kickoff.
  bool _scanStarted = false;

  Future<void> _scan() async {
    final entries = <_QuickStartEntry>[];
    await _scanWebLlmEntries(entries);
    await _scanTransformersJsEntries(entries);
    if (mounted) setState(() => _entries = entries);
  }

  Future<void> _scanWebLlmEntries(List<_QuickStartEntry> entries) async {
    if (!_webLlm.isAvailable) return;
    for (final preset in webLlmModelPresets) {
      final info = await _queryCache(() => _webLlm.modelCacheInfo(preset.id));
      if (info != null && info.cached) {
        entries.add(
          _QuickStartEntry(
            kind: _QuickStartKind.webllm,
            preset: preset,
            title: preset.displayName,
            sizeLabel: preset.sizeLabel,
            bytes: info.bytes,
          ),
        );
      }
    }
  }

  Future<void> _scanTransformersJsEntries(
    List<_QuickStartEntry> entries,
  ) async {
    if (!_transformersJs.isAvailable) return;
    for (final preset in transformersJsModelPresets) {
      final info = await _queryCache(
        () => _transformersJs.modelCacheInfo(preset.id),
      );
      if (info != null && info.cached) {
        entries.add(
          _QuickStartEntry(
            kind: _QuickStartKind.transformersJs,
            preset: preset,
            title: preset.displayName,
            sizeLabel: preset.sizeLabel,
            bytes: info.bytes,
          ),
        );
      }
    }
  }

  /// Cache queries are best effort: a blocked storage API hides the row
  /// rather than breaking the scan (mirrors the cache sections' `null`
  /// handling).
  Future<T?> _queryCache<T>(Future<T?> Function() query) async {
    try {
      return await query();
    } on Object {
      return null;
    }
  }

  Future<void> _use(_QuickStartEntry entry) async {
    setState(() {
      _busy = true;
      _error = null;
      _loadFraction = null;
      _loadStatus = null;
    });
    try {
      final config = await switch (entry.kind) {
        _QuickStartKind.webllm => _loadWebLlm(
          entry.preset as WebLlmModelPreset,
        ),
        _QuickStartKind.transformersJs => _loadTransformersJs(
          entry.preset as TransformersJsModelPreset,
        ),
      };
      if (!mounted) return;
      await widget.onConnect(config);
    } catch (e) {
      if (mounted) {
        setState(() => _error = e is StateError ? e.message : e.toString());
      }
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _loadFraction = null;
          _loadStatus = null;
        });
      }
    }
  }

  /// Loads a cached WebLLM model (weights already in CacheStorage, so this
  /// pays shader compilation only) and builds its [AgentConfig] — the same
  /// shape the settings form's on-device connect produces.
  Future<AgentConfig> _loadWebLlm(WebLlmModelPreset preset) async {
    final sub = _webLlm.progressEvents.listen(_onWebLlmProgress);
    try {
      await _webLlm.loadModel(preset);
    } finally {
      // Not awaited — see the settings form's connect flow (zone-scheduled
      // cancel futures can stall widget tests).
      unawaited(sub.cancel());
    }
    return AgentConfig(
      providerKind: webLlmProviderKind,
      modelId: preset.id,
      baseUrl: '',
      apiKey: '',
      contextWindow: preset.contextWindow,
      maxTokens: 1024,
    );
  }

  /// Loads a cached transformers.js model (ONNX weights already in
  /// CacheStorage) and builds its [AgentConfig].
  Future<AgentConfig> _loadTransformersJs(
    TransformersJsModelPreset preset,
  ) async {
    final sub = _transformersJs.progressEvents.listen(
      _onTransformersJsProgress,
    );
    try {
      await _transformersJs.loadModel(preset);
    } finally {
      unawaited(sub.cancel());
    }
    return AgentConfig(
      providerKind: transformersJsProviderKind,
      modelId: preset.id,
      baseUrl: '',
      apiKey: '',
      contextWindow: preset.contextWindow,
      maxTokens: 1024,
      supportsImages: preset.supportsVision,
    );
  }

  void _onWebLlmProgress(WebLlmProgress report) {
    if (!mounted) return;
    setState(() {
      _loadFraction = report.fraction;
      _loadStatus = report.text;
    });
  }

  void _onTransformersJsProgress(TransformersJsProgress report) {
    if (!mounted) return;
    setState(() {
      _loadFraction = report.fraction;
      _loadStatus = report.text;
    });
  }

  @override
  Widget build(BuildContext context) {
    // The product flag gate (gh-2556): a branded build with on-device
    // models hidden ships without the quick-start block at all.
    if (!ProductConfigScope.of(context).onDeviceModelsEnabled) {
      return const SizedBox.shrink();
    }
    final entries = _entries;
    // Hidden while scanning and when nothing is downloaded.
    if (entries == null || entries.isEmpty) {
      return const SizedBox.shrink();
    }
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(context.l10n.quickStartTitle, style: theme.textTheme.titleSmall),
        const SizedBox(height: 4),
        Text(context.l10n.quickStartSubtitle, style: theme.textTheme.bodySmall),
        const SizedBox(height: 4),
        for (final entry in entries)
          ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: Text(entry.title),
            subtitle: Text(
              entry.bytes != null
                  ? context.l10n.quickStartCachedLabel(
                      _formatBytes(entry.bytes!),
                      entry.sizeLabel,
                    )
                  : entry.sizeLabel,
            ),
            trailing: FilledButton.tonal(
              onPressed: _busy ? null : () => _use(entry),
              child: Text(context.l10n.quickStartUse),
            ),
          ),
        if (_busy) ...[
          const SizedBox(height: 4),
          LinearProgressIndicator(value: _loadFraction),
          const SizedBox(height: 4),
          Text(
            _loadStatus != null && _loadStatus!.isNotEmpty
                ? _loadStatus!
                : context.l10n.quickStartLoading,
            style: theme.textTheme.bodySmall,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ],
        if (_error != null) ...[
          const SizedBox(height: 4),
          Text(_error!, style: TextStyle(color: theme.colorScheme.error)),
        ],
        const SizedBox(height: 8),
        const Divider(),
        const SizedBox(height: 16),
      ],
    );
  }
}

/// Human-readable byte count for cached-weights sizes (`1.2 GB`, `750 MB`).
String _formatBytes(int bytes) {
  if (bytes >= 1 << 30) return '${(bytes / (1 << 30)).toStringAsFixed(1)} GB';
  if (bytes >= 1 << 20) return '${bytes ~/ (1 << 20)} MB';
  if (bytes >= 1 << 10) return '${bytes ~/ (1 << 10)} KB';
  return '$bytes B';
}
