/// The `memory:` section of `~/.fah/config.yaml`: where the long-term
/// memory stores live. Defaults (no section) keep the historical layout —
/// `<projectRoot>/.fah/memory` and `$HOME/.fah/memory`. Setting
/// [projectPath] inside the repository (e.g. `./memory`) makes the
/// project memory committable: anyone cloning the repo gets its memory.
/// The optional `sync:` sub-section points at the hosted store (gh-2607).
library;

import 'exceptions.dart';

/// The `memory.sync:` sub-section: the hosted memory store pointer plus
/// the runner identity the legs already carry (a pinned identity:
/// [runnerId] here or the `FAH_RUNNER_ID` env var; without either every
/// replica mints a machine-unique default and says so via onDegrade).
/// The token rides as an
/// env-var NAME ([tokenEnv]) — the io host resolves the value at boot and
/// no secret value ever lands in a config file. With no [url] the sync
/// stays disabled and the tools keep working on the local store.
final class MemorySyncConfig {
  const MemorySyncConfig({this.url, this.tokenEnv, this.runnerId});

  /// Parses the sub-section strictly: a non-map node, unknown keys, and
  /// non-string values throw [ConfigException] (a typo must surface, not
  /// silently send memory to the wrong backend).
  factory MemorySyncConfig.fromYaml(Object? node) {
    if (node is! Map) {
      throw const ConfigException(
        'memory.sync must be a map (url/tokenEnv/runnerId)',
      );
    }
    String? url;
    String? tokenEnv;
    String? runnerId;
    for (final entry in node.entries) {
      final key = '${entry.key}';
      final value = entry.value;
      if (value is! String) {
        throw ConfigException('memory.sync.$key must be a string');
      }
      switch (key) {
        case 'url':
          url = value;
        case 'tokenEnv':
          tokenEnv = value;
        case 'runnerId':
          runnerId = value;
        default:
          throw ConfigException(
            'memory.sync: unknown key "$key" '
            '(known: url, tokenEnv, runnerId)',
          );
      }
    }
    return MemorySyncConfig(url: url, tokenEnv: tokenEnv, runnerId: runnerId);
  }

  /// The hosted store base URL (null = sync disabled, local-only mode).
  final String? url;

  /// The NAME of the env var carrying the factory/DAP token. Never the
  /// value itself — no new secrets, no secrets in configs.
  final String? tokenEnv;

  /// Explicit runner id (optional; the host derives one when absent).
  final String? runnerId;

  /// Whether hosted sync is configured (a backend url is present).
  bool get isEnabled => url != null && url!.isNotEmpty;
}

/// Parsed `memory:` section. Both fields optional; null = default path.
final class MemoryConfig {
  const MemoryConfig({this.projectPath, this.userPath, this.sync});

  /// Parses the section strictly: a non-map node, unknown keys, and
  /// non-string values throw [ConfigException] (a typo must surface, not
  /// silently write memory somewhere unexpected).
  factory MemoryConfig.fromYaml(Object? node) {
    if (node is! Map) {
      throw const ConfigException(
        'memory: section must be a map (projectPath/userPath/sync)',
      );
    }
    String? projectPath;
    String? userPath;
    MemorySyncConfig? sync;
    for (final entry in node.entries) {
      final key = '${entry.key}';
      final value = entry.value;
      if (key == 'sync') {
        sync = value == null ? null : MemorySyncConfig.fromYaml(value);
        continue;
      }
      if (value is! String) {
        throw ConfigException('memory.$key must be a string path');
      }
      switch (key) {
        case 'projectPath':
          projectPath = value;
        case 'userPath':
          userPath = value;
        default:
          throw ConfigException(
            'memory: unknown key "$key" (known: projectPath, userPath, sync)',
          );
      }
    }
    return MemoryConfig(
      projectPath: projectPath,
      userPath: userPath,
      sync: sync,
    );
  }

  /// Project-scope storage path. Absolute used as-is; relative resolves
  /// against the project root.
  final String? projectPath;

  /// User-scope storage path. A leading `~/` expands against the user
  /// home; absolute used as-is; relative resolves against the user root.
  final String? userPath;

  /// The hosted-sync sub-section (null = not configured).
  final MemorySyncConfig? sync;

  /// Resolves [projectPath] against [projectRoot] (null → the default
  /// `<projectRoot>/.fah/memory`).
  String resolveProjectPath(String projectRoot) {
    final path = projectPath;
    if (path == null || path.isEmpty) return '$projectRoot/.fah/memory';
    if (path.startsWith('/')) return path;
    final stripped = path.startsWith('./') ? path.substring(2) : path;
    return '$projectRoot/$stripped';
  }

  /// Resolves [userPath] against [userRoot] (null → the default
  /// `<userRoot>/.fah/memory`; `~/x` → `<userRoot>/x`).
  String resolveUserPath(String userRoot) {
    final path = userPath;
    if (path == null || path.isEmpty) return '$userRoot/.fah/memory';
    if (path.startsWith('~/')) return '$userRoot/${path.substring(2)}';
    if (path.startsWith('/')) return path;
    final stripped = path.startsWith('./') ? path.substring(2) : path;
    return '$userRoot/$stripped';
  }
}
