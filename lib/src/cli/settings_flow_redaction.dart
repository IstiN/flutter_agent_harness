/// The settings-hub Redaction flow of [AgentCli] (issue #391): quick
/// toggles, the entropy knobs, the allowlist and per-tool policy lists,
/// per-layer toggles and a stats reset for the `redact:` yaml section.
/// Split out of `settings_flow.dart` for the repo's 2800-line size gate.
/// A facade library importing `agent_cli.dart`, so the extension reaches
/// the class's public/@internal surface with no other change.
library;

import 'dart:convert';

import 'package:meta/meta.dart';
import 'package:yaml/yaml.dart';

import '../config/config_service.dart';
import '../env/execution_env.dart';
import '../redact/redaction_types.dart';

import 'agent_cli.dart';
import 'provider_flow.dart';

extension RedactionFlow on AgentCli {
  /// The settings-hub row and `/settings` summary label for redaction
  /// (issue #391): the live pipeline state, or plain `off` when the boot
  /// config disabled redaction (no pipeline exists).
  /// Internal: shared across the agent_cli facade files.
  @internal
  String redactionStatusLabel() {
    final pipeline = config.redactionPipeline;
    if (pipeline == null) return 'off';
    final cfg = pipeline.config;
    return '${cfg.enabled ? 'on' : 'off'}, '
        'block ${cfg.blockMode ? 'on' : 'off'}, '
        '${pipeline.stats.total} match(es) this session';
  }

  /// The pipeline's effective config, or the parser defaults when no
  /// pipeline is running.
  RedactionConfig get _redactionConfig =>
      config.redactionPipeline?.config ?? const RedactionConfig();

  /// Settings → Redaction: the `redact:` yaml section as an interactive
  /// flow (issue #391) — quick toggles, the entropy knobs, the allowlist
  /// and per-tool policy lists, per-layer toggles and a stats reset.
  /// Writes go through the surgical validated-yaml upsert into the USER
  /// config (the machine-level file `fa config set redact…` also uses);
  /// with a live pipeline the saved section is reloaded from disk and
  /// installed on the spot, without one the note honestly defers to the
  /// next boot. Loops until the pick is cancelled or `done`.
  Future<void> startRedactionFlow() async {
    for (;;) {
      final picked = await pickOption('redaction', _redactionMenuOptions());
      if (picked == null || picked == menuDoneKey) return;
      await _applyRedactionPick(picked);
    }
  }

  /// Dispatches one [startRedactionFlow] menu pick; the caller re-renders
  /// the menu afterwards. Split out to keep each function's complexity
  /// under the repo's CRAP gate.
  Future<void> _applyRedactionPick(String picked) async {
    switch (picked) {
      case 'enabled':
        await _writeRedactionKey(const [
          redactSectionKey,
          'enabled',
        ], '${!_redactionConfig.enabled}');
      case 'blockMode':
        await _writeRedactionKey(const [
          redactSectionKey,
          'blockMode',
        ], '${!_redactionConfig.blockMode}');
      case 'minEntropy':
        await _askRedactionScalar(const [
          redactSectionKey,
          redactionKeyMinEntropy,
        ], 'min entropy in bits/char');
      case 'minLength':
        await _askRedactionScalar(const [
          redactSectionKey,
          redactionKeyMinLength,
        ], 'min token length');
      case 'allowlist':
        await _askRedactionList(const [
          redactSectionKey,
          redactionKeyAllowlist,
        ], 'allowlist regex(es)');
      case 'toolAllow':
        await _askRedactionList(const [
          redactSectionKey,
          redactionKeyToolAllow,
        ], 'tool allow (only these)');
      case 'toolDeny':
        await _askRedactionList(const [
          redactSectionKey,
          'toolDeny',
        ], 'tool deny (never redacted)');
      case 'layers':
        await _redactionLayersFlow();
      case 'reset':
        _resetRedactionStats();
    }
  }

  /// The main menu of [startRedactionFlow]: one row per editable field of
  /// the section plus the quick actions. Pure builder.
  List<FlowOption> _redactionMenuOptions() {
    final cfg = _redactionConfig;
    final layers = RedactionLayer.values;
    return [
      (
        'enabled',
        'Toggle redaction',
        cfg.enabled ? 'on → off' : toggleDirectionOn,
      ),
      (
        'blockMode',
        'Toggle block mode',
        cfg.blockMode ? 'on → off' : toggleDirectionOn,
      ),
      (
        redactionKeyMinEntropy,
        'Entropy threshold',
        '${cfg.minEntropy} bits/char',
      ),
      (redactionKeyMinLength, 'Entropy min length', '${cfg.minLength} chars'),
      (
        redactionKeyAllowlist,
        'Allowlist regexes',
        '${cfg.allowlistRegexes.length} pattern(s)',
      ),
      (
        redactionKeyToolAllow,
        'Tool allow list',
        cfg.toolAllow.isEmpty ? '(all tools)' : cfg.toolAllow.join(', '),
      ),
      (
        'toolDeny',
        'Tool deny list',
        cfg.toolDeny.isEmpty ? '(none)' : cfg.toolDeny.join(', '),
      ),
      (
        'layers',
        'Layer toggles',
        '${layers.where(cfg.isLayerEnabled).length}/${layers.length} on',
      ),
      (
        'reset',
        'Reset stats',
        '${config.redactionPipeline?.stats.total ?? 0} match(es)',
      ),
      (menuDoneKey, menuDoneLabel, ''),
    ];
  }

  /// The shared write path: a USER-file upsert of [segments] → [value]
  /// with the whole `redact:` section validated by the real parser first
  /// (AC4: the parser's verbatim error, nothing written), then the
  /// reload-after-write that installs the saved section on the live
  /// pipeline (AC3/E3).
  Future<void> _writeRedactionKey(List<String> segments, String value) async {
    if (userConfigPath() == null) {
      io.writeln('redaction: no user config on this host — not saved');
      return;
    }
    final wrote = await upsertConfigYaml(
      segments,
      value,
      projectScope: false,
      validate: validateRedactSection,
      note: _redactionNote(),
    );
    if (wrote) await _reloadRedactionPipeline();
  }

  /// The honest liveness note (AC3): the flow installs the saved section
  /// into the running pipeline whenever one exists; only the pipeline-less
  /// boot (`redact.enabled: false`) must wait for the next start.
  String _redactionNote() => config.redactionPipeline == null
      ? applicationNote(redactSectionKey)
      : 'applies live — the running pipeline reloads the saved section';

  /// Reload-after-write (E3): what's live is what's on disk — the saved
  /// file is re-parsed and installed on the pipeline, so a concurrent
  /// editor's values survive and the menu re-renders the fresh state.
  Future<void> _reloadRedactionPipeline() async {
    final pipeline = config.redactionPipeline;
    final path = userConfigPath();
    if (pipeline == null || path == null) return;
    switch (await env.readTextFile(path)) {
      case Ok(:final value):
        final doc = loadYaml(value);
        pipeline.config = RedactionConfig.fromYaml(
          doc is YamlMap ? doc['redact'] as Map<dynamic, dynamic>? : null,
        );
      case Err():
        // The write just succeeded; a read race keeps the current live
        // config — the next write re-syncs.
        break;
    }
  }

  /// The scalar-field branch (entropy knobs): an empty answer keeps the
  /// current value; a non-number is refused before any write (the boot
  /// parser would silently fall back to the default, breaking the
  /// round-trip AC).
  Future<void> _askRedactionScalar(List<String> segments, String label) async {
    final current = segments.last == redactionKeyMinEntropy
        ? _redactionConfig.minEntropy
        : _redactionConfig.minLength;
    final answer = await askLine("$label (empty keeps '$current'): ");
    if (answer == null) return;
    final value = answer.trim();
    if (value.isEmpty) return;
    final parsed = segments.last == redactionKeyMinLength
        ? int.tryParse(value)
        : double.tryParse(value);
    if (parsed == null) {
      io.writeln('not saved: ${segments.last} must be a number (got "$value")');
      return;
    }
    await _writeRedactionKey(segments, value);
  }

  /// The list-field branch (allowlist, toolAllow, toolDeny): a
  /// comma-separated answer renders as a yaml block list, `-` clears, an
  /// empty answer keeps the current value.
  Future<void> _askRedactionList(List<String> segments, String label) async {
    final current = switch (segments.last) {
      redactionKeyAllowlist => _redactionConfig.allowlistRegexes.length,
      redactionKeyToolAllow => _redactionConfig.toolAllow.length,
      _ => _redactionConfig.toolDeny.length,
    };
    final answer = await askLine(
      "$label, comma-separated ('-' clears; empty keeps the current "
      "$current): ",
    );
    if (answer == null) return;
    final value = answer.trim();
    if (value.isEmpty) return;
    final entries = value == '-'
        ? const <String>[]
        : [
            for (final entry in value.split(','))
              if (entry.trim().isNotEmpty) entry.trim(),
          ];
    await _writeRedactionKey(segments, jsonEncode(entries));
  }

  /// The per-layer toggle submenu: one row per [RedactionLayer], each
  /// flip persisted as `redact.layers.<name>`. Loops until cancelled or
  /// `done`.
  Future<void> _redactionLayersFlow() async {
    for (;;) {
      final cfg = _redactionConfig;
      final picked = await pickOption('redaction layers', [
        for (final layer in RedactionLayer.values)
          (layer.name, layer.name, cfg.isLayerEnabled(layer) ? 'on' : 'off'),
        (menuDoneKey, menuDoneLabel, ''),
      ]);
      if (picked == null || picked == menuDoneKey) return;
      await _writeRedactionKey([
        redactSectionKey,
        'layers',
        picked,
      ], '${!cfg.isLayerEnabled(RedactionLayer.values.byName(picked))}');
    }
  }

  /// The stats-reset action: zeroes the pipeline counters (the same
  /// counters `/redact stats` prints).
  void _resetRedactionStats() {
    final pipeline = config.redactionPipeline;
    if (pipeline == null) {
      io.writeln('redaction: pipeline not running on this host');
      return;
    }
    pipeline.stats.reset();
    io.writeln('redaction stats reset');
  }
}
