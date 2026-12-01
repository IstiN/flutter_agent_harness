/// The settings-hub Images flow of [AgentCli] (issue #395): the image
/// registry kill switch and the per-request caps. Split out of
/// `settings_flow.dart` for the repo's 2800-line size gate. A facade
/// library importing `agent_cli.dart`, so the extension reaches the
/// class's public/@internal surface with no other change.
library;

import 'package:meta/meta.dart';
import 'package:yaml/yaml.dart';

import '../agent/image_registry.dart'
    show ImageRegistryConfig, imageRegistryConfig;
import '../env/execution_env.dart';

import 'agent_cli.dart';
import 'cli_config.dart';
import 'provider_flow.dart';

extension ImagesFlow on AgentCli {
  /// The settings-hub row and `/settings` summary label for the image
  /// registry (issue #395): the kill-switch state (what `registry: false`
  /// means — byte-identical legacy requests) and the per-request caps.
  /// Internal: shared across the agent_cli facade files.
  @internal
  String imagesStatusLabel() {
    final cfg = imageRegistryConfig;
    return '${cfg.enabled ? 'on' : 'off · legacy request shape'} · '
        'cap ${cfg.maxPerRequest} · '
        '~${(cfg.maxBytesPerRequest / (1024 * 1024)).toStringAsFixed(0)}MB';
  }

  /// Settings → Images: the `images:` config section (issue #395) — the
  /// registry kill switch (`images.registry: false` reproduces today's
  /// request shape byte-for-byte) and the per-request unique-image cap.
  /// Writes go through the surgical validated-yaml upsert into the USER
  /// config (the file `bin/fah.dart` boots the registry from), and every
  /// successful write re-publishes the process-wide [imageRegistryConfig]
  /// from the saved file — the request build consults that global, so the
  /// change lands on the next request build without a restart (AC3/E3:
  /// what's live is what's on disk). Loops until cancelled or `done`.
  Future<void> startImagesFlow() async {
    for (;;) {
      final picked = await pickOption(imagesSectionKey, _imagesMenuOptions());
      if (picked == null || picked == menuDoneKey) return;
      await _applyImagesPick(picked);
    }
  }

  /// Dispatches one [startImagesFlow] menu pick; the caller re-renders
  /// the menu afterwards. Split out to keep each function's complexity
  /// under the repo's CRAP gate.
  Future<void> _applyImagesPick(String picked) async {
    switch (picked) {
      case 'registry':
        await _writeImagesKey(const [
          imagesSectionKey,
          'registry',
        ], '${!imageRegistryConfig.enabled}');
      case 'maxPerRequest':
        await _askImagesCap();
      case 'maxBytesPerRequest':
        await _askImagesByteCap();
    }
  }

  /// The main menu of [startImagesFlow]: one row per editable field of
  /// the section. Pure builder.
  List<FlowOption> _imagesMenuOptions() {
    final cfg = imageRegistryConfig;
    return [
      (
        'registry',
        'Toggle registry (kill switch)',
        cfg.enabled
            ? 'on → off (byte-identical legacy requests)'
            : toggleDirectionOn,
      ),
      (
        'maxPerRequest',
        'Per-request cap',
        '${cfg.maxPerRequest} unique image(s) per request',
      ),
      (
        'maxBytesPerRequest',
        'Per-request image budget',
        '~${(cfg.maxBytesPerRequest / (1024 * 1024)).toStringAsFixed(0)}MB '
            'of base64 per request',
      ),
      (menuDoneKey, menuDoneLabel, ''),
    ];
  }

  /// The cap branch: an empty answer keeps the current value; anything
  /// else rides verbatim into the yaml upsert — the strict boot parser
  /// ([parseImagesSection]) validates the edited section BEFORE the
  /// write, so a bad value prints the parser's own message and nothing
  /// is written (AC4).
  Future<void> _askImagesCap() async {
    final current = imageRegistryConfig.maxPerRequest;
    final answer = await askLine("per-request cap (empty keeps '$current'): ");
    if (answer == null) return;
    final value = answer.trim();
    if (value.isEmpty) return;
    await _writeImagesKey(const [imagesSectionKey, 'maxPerRequest'], value);
  }

  /// The per-request image byte budget prompt (issue #1916): a plain
  /// integer of base64 chars (the wire size of one request's images).
  Future<void> _askImagesByteCap() async {
    final current = imageRegistryConfig.maxBytesPerRequest;
    final currentMb = (current / (1024 * 1024)).toStringAsFixed(0);
    final answer = await askLine(
      "per-request image budget in bytes (empty keeps '$current, ~$currentMb MB'): ",
    );
    if (answer == null) return;
    final value = answer.trim();
    if (value.isEmpty) return;
    await _writeImagesKey(const [
      imagesSectionKey,
      'maxBytesPerRequest',
    ], value);
  }

  /// The shared write path: a USER-file upsert of [segments] → [value]
  /// validated with the real boot parser first, then reload-after-write
  /// republishes the global the request build consults.
  Future<void> _writeImagesKey(List<String> segments, String value) async {
    if (userConfigPath() == null) {
      io.writeln('images: no user config on this host — not saved');
      return;
    }
    final wrote = await upsertConfigYaml(
      segments,
      value,
      projectScope: false,
      validate: parseImagesSection,
    );
    if (wrote) await _reloadImageRegistry();
  }

  /// Reload-after-write (E3): the process-wide registry settings are
  /// re-parsed from the saved file, so the next request build applies
  /// exactly what's on disk and a concurrent editor's values survive.
  Future<void> _reloadImageRegistry() async {
    final path = userConfigPath();
    if (path == null) return;
    switch (await env.readTextFile(path)) {
      case Ok(:final value):
        final doc = loadYaml(value);
        imageRegistryConfig =
            parseImagesSection(doc is YamlMap ? doc['images'] : null) ??
            const ImageRegistryConfig();
      case Err():
        // The write just succeeded; a read race keeps the current live
        // config — the next write re-syncs.
        break;
    }
  }
}
