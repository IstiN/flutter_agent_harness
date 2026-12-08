// The `/cube` command family (fa_cube Phase 1): line-mode status and live
// management of the session's sandbox profile over [cubeEnv]. Output is
// plain `io.writeln` lines, styled like the other info commands — no TUI
// picker. The settings-hub Cube sandbox flow shares the resolve/apply/
// deactivate helpers below so the switch logic lives in one place.
//
// A facade library importing `agent_cli.dart`, so the extension reaches
// the class's public/@internal surface with no other change.
library;

import 'package:meta/meta.dart';

import '../cube/cube.dart';
import '../env/execution_env.dart';
import '../exceptions.dart';

import 'agent_cli.dart';

typedef StringListPair = (String?, List<String>);
typedef StringStringStringTriple = (String, String, String);

/// Usage line printed for an unknown `/cube` subcommand.
const String _cubeUsage =
    'usage: /cube [list | use <name-or-path> [--allow-degrade] | off | '
    'reload | templates | install <id> | cache status | cache clear]';

/// The `/cube` invocation: the subcommand (`null` for a bare `/cube`) and
/// its whitespace-split operand tokens. Split out of
/// [CubeCommands.handleCubeCommand] to keep it under the CRAP ratchet.
StringListPair _parseCubeInvocation(String rest) {
  final parts = rest.isEmpty ? const <String>[] : rest.split(RegExp(r'\s+'));
  return (parts.isEmpty ? null : parts.first, parts);
}

/// The `/cube` command family on [AgentCli].
extension CubeCommands on AgentCli {
  /// Dispatches `/cube` and its subcommands.
  @internal
  Future<void> handleCubeCommand(String rest) async {
    final (sub, parts) = _parseCubeInvocation(rest);
    if (sub == null) return _printCubeStatus();
    if (sub == 'cache') return _handleCubeCacheCommand(parts);
    if (sub == 'templates') return _cubeTemplates();
    if (sub == 'install') return _cubeInstall(parts.skip(1).join(' '));
    switch (sub) {
      case 'list':
        await _cubeList();
      case 'use':
        await _cubeUse(parts.skip(1).join(' '));
      case 'off':
        await _cubeOff();
      case 'reload':
        await _cubeReload();
      default:
        io.writeln(_cubeUsage);
    }
  }

  /// `/cube cache [clear]` — cache status or a best-effort invalidation.
  Future<void> _handleCubeCacheCommand(List<String> parts) async {
    if (parts.length > 1 && parts[1] == 'clear') {
      await _cubeCacheClear();
    } else {
      _printCubeCacheStatus();
    }
  }

  /// The bare `/cube` branch: the active profile's identity, backend,
  /// policy summary and cache — or the disabled note.
  void _printCubeStatus() {
    final spec = cubeEnv.activeSpec;
    if (spec == null) {
      io.writeln('cube: disabled (full host access)');
      io.writeln('  network gate: $_networkGateStatus');
      return;
    }
    final description = spec.description;
    io.writeln(
      'cube: ${spec.name}${description == null ? '' : ' — $description'}',
    );
    final osName = config.osName;
    io.writeln(
      '  backend: '
      '${osName == null ? 'host passthrough' : cubeBackendForPlatform(osName).describe()}'
      '${spec.allowDegrade ? ' (policy degrade allowed)' : ''}',
    );
    final allow = spec.tools.allow.toList()..sort();
    io.writeln(
      '  tools allow: ${allow.isEmpty ? '(none — every command denied)' : allow.join(', ')}',
    );
    final deny = spec.tools.deny.toList()..sort();
    if (deny.isNotEmpty) io.writeln('  tools deny: ${deny.join(', ')}');
    final hosts = [for (final rule in spec.network.allow) rule.host];
    io.writeln(
      '  network allow: ${hosts.isEmpty ? '(none — all network denied)' : hosts.join(', ')}',
    );
    final agentTools = spec.agentTools;
    if (agentTools.restricts) {
      final allowed = (agentTools.allow ?? const {'*'}).toList()..sort();
      final withheld = agentTools.deny.toList()..sort();
      io.writeln(
        '  agent tools: ${allowed.join(', ')}'
        '${withheld.isEmpty ? '' : ' (deny ${withheld.join(', ')})'}',
      );
    }
    io.writeln('  network gate: $_networkGateStatus');
    io.writeln('  cache: ${_cubeCacheLine(spec)}');
  }

  /// The `network gate:` status value (issue #682): `on` under an active
  /// cube, `off` in passthrough (allow-all), `n/a` when this host runs
  /// the web tools without a gate.
  String get _networkGateStatus => webNetworkGate == null
      ? 'n/a'
      : cubeEnv.activeSpec == null
      ? 'off'
      : 'on';

  /// `/cube list` — the cube manifests available for this project plus the
  /// built-in security-level presets.
  Future<void> _cubeList() async {
    final dir = '${env.cwd}/.fah/cubes';
    final names = await _projectCubeNames();
    if (names == null) {
      io.writeln('cube: no cubes directory ($dir)');
      return;
    }
    if (names.isEmpty) {
      io.writeln('cube: no cubes in $dir');
    }
    for (final name in names) {
      io.writeln('  $name');
    }
    if (names.isNotEmpty) io.writeln('');
    io.writeln('built-in presets (usable with /cube use <id>):');
    for (final preset in CubePresets.all) {
      io.writeln('  ${preset.id} — ${preset.title}: ${preset.description}');
    }
  }

  /// `/cube use <name-or-path>` — resolve a manifest and enforce it from now
  /// on. A target containing `/` is a path, anything else a cube name.
  Future<void> _cubeUse(String args) async {
    // Tokenized, not suffix-matched: only a standalone `--allow-degrade`
    // token opts in (`dev--allow-degrade` stays a plain target name).
    final tokens = args.trim().split(RegExp(r'\s+'));
    final allowDegrade = tokens.contains('--allow-degrade');
    final target = tokens.where((t) => t != '--allow-degrade').join(' ');
    // SEC-05 escape hatch: `/cube use <preset> --allow-degrade` opts a
    // kernel spec into policy-mode fallback on hosts without an
    // enforcing backend. Explicit per invocation, remembered for reload;
    // a settings-hub selection never carries it.
    if (target.isEmpty) {
      io.writeln('usage: /cube use <name-or-path> [--allow-degrade]');
      return;
    }
    final resolved = await _resolveCubeTarget(target);
    if (resolved == null) return;
    // The opt-in is only meaningful for kernel specs; on a policy spec it
    // is dropped (and the suffix is not rendered).
    final kernelSpec = resolved.backend == CubeBackendMode.kernel;
    final degrade = allowDegrade && kernelSpec;
    final spec = degrade ? resolved.withAllowDegrade() : resolved;
    await _activateCube(spec, target, allowDegrade: degrade);
    io.writeln(
      'cube: ${spec.name} active'
      '${degrade ? ' (policy degrade allowed)' : ''}',
    );
  }

  /// `/cube off` — leave sandbox mode; every operation forwards untouched.
  Future<void> _cubeOff() async {
    if (cubeEnv.activeSpec == null) {
      io.writeln('cube: already off (full host access)');
      return;
    }
    await _deactivateCube();
    io.writeln('cube: off (full host access)');
  }

  /// `/cube reload` — re-resolve the remembered source (boot flag/config or
  /// the last `/cube use`) and enforce it again.
  Future<void> _cubeReload() async {
    final source = cubeSource;
    if (source == null) {
      io.writeln('cube: no source to reload (use /cube use <name-or-path>)');
      return;
    }
    final resolved = await _resolveCubeTarget(source);
    if (resolved == null) return;
    // A remembered `/cube use --allow-degrade` re-applies loudly (it is
    // meaningless — and therefore dropped — for policy-backend specs).
    final degrade =
        cubeUseAllowDegrade && resolved.backend == CubeBackendMode.kernel;
    await _activateCube(
      degrade ? resolved.withAllowDegrade() : resolved,
      source,
      allowDegrade: degrade,
    );
    io.writeln(
      'cube: ${resolved.name} reloaded'
      '${degrade ? ' (policy degrade allowed)' : ''}',
    );
  }

  /// `/cube templates` — the fa1.dev registry catalog.
  Future<void> _cubeTemplates() async {
    final templates = await _cubeRegistryTemplates();
    if (templates == null) return;
    io.writeln(
      'cube registry (${_registryClient.baseUrl}): '
      '${templates.length} template${templates.length == 1 ? '' : 's'}',
    );
    for (final template in templates) {
      io.writeln(
        '  ${template.id} — ${template.name}: '
        '${template.description}',
      );
    }
  }

  /// `/cube install <id>` — download the template manifest, verify its
  /// sha256 and write it to `.fah/cubes/<id>.yaml`.
  Future<void> _cubeInstall(String id) async {
    if (id.isEmpty) {
      io.writeln('usage: /cube install <template-id>');
      return;
    }
    final templates = await _cubeRegistryTemplates();
    if (templates == null) return;
    final matches = templates.where((t) => t.id == id).toList();
    if (matches.isEmpty) {
      io.writeln(
        'cube registry: no template "$id" — '
        '${templates.length} available, try /cube templates',
      );
      return;
    }
    final template = matches.single;
    final String yaml;
    try {
      yaml = await _registryClient.download(template);
    } on ConfigException catch (error) {
      io.writeln(error.message);
      return;
    }
    final path = '${env.cwd}/.fah/cubes/${template.id}.yaml';
    final write = await env.writeFile(path, yaml);
    if (write is Err) {
      io.writeln('cube: cannot write $path');
      return;
    }
    io.writeln(
      'cube: installed $path '
      '(sha256 ${template.sha256.substring(0, 8)}…) — '
      'apply it with /cube use ${template.id}',
    );
  }

  /// The registry client: fa1.dev by default, the host/test client
  /// injected through [AgentCliConfig.cubeRegistryClient].
  CubeRegistryClient get _registryClient => CubeRegistryClient(
    baseUrl: CubeRegistryClient.defaultBaseUrl,
    client: config.cubeRegistryClient,
  );

  /// Fetches the registry catalog; null (after a clean error line) on any
  /// failure — a broken registry never crashes the REPL.
  Future<List<CubeRegistryTemplate>?> _cubeRegistryTemplates() async {
    try {
      return await _registryClient.templates();
    } on ConfigException catch (error) {
      io.writeln(error.message);
      return null;
    }
  }

  /// `/cube cache status` — key, root and policy of the active cube's cache.
  void _printCubeCacheStatus() {
    final spec = cubeEnv.activeSpec;
    if (spec == null) {
      io.writeln('cube: no cube active');
      return;
    }
    final manager = CubeCacheManager(cubeEnv, spec);
    io.writeln('cube cache key: ${manager.cacheKey}');
    io.writeln('  root: ${manager.cacheRoot}');
    io.writeln('  ${_cubeCacheLine(spec)}');
  }

  /// `/cube cache clear` — drop the active cube's cache entry.
  Future<void> _cubeCacheClear() async {
    final spec = cubeEnv.activeSpec;
    if (spec == null) {
      io.writeln('cube: no cube active');
      return;
    }
    final manager = CubeCacheManager(cubeEnv, spec);
    await manager.clear();
    io.writeln('cube cache cleared (${manager.cacheRoot})');
  }

  /// Best-effort cache restore: one warning line on failure, never a crash.
  Future<void> _cubeRestoreQuietly(CubeSpec spec) async {
    try {
      await CubeCacheManager(cubeEnv, spec).restoreIfNeeded();
    } on Object catch (error) {
      io.writeln('cube: cache restore failed: $error');
    }
  }

  /// One-line cache summary: content key plus enabled/restore/ttl.
  String _cubeCacheLine(CubeSpec spec) {
    final ttl = spec.cache.ttl;
    return 'key ${CubeCacheManager(cubeEnv, spec).cacheKey}, '
        '${spec.cache.enabled ? 'enabled' : 'disabled'}, '
        'restore ${spec.cache.restore ? 'on' : 'off'}'
        '${ttl == null ? '' : ', ttl ${ttl.inSeconds}s'}';
  }

  /// The cube names under `<cwd>/.fah/cubes/*.yaml`, sorted. Null when the
  /// directory is missing, empty when it holds no manifests — shared by
  /// `/cube list` and the settings-hub Cube sandbox flow.
  Future<List<String>?> _projectCubeNames() async {
    final listing = await env.listDir('${env.cwd}/.fah/cubes');
    switch (listing) {
      case Err():
        return null;
      case Ok(:final value):
        return [
          for (final entry in value)
            if (entry.kind == FileKind.file && entry.name.endsWith('.yaml'))
              entry.name.substring(0, entry.name.length - '.yaml'.length),
        ]..sort();
    }
  }

  /// Resolves a cube name-or-path to a spec: a target containing `/` is a
  /// manifest path, anything else a cube name. Returns null (after printing
  /// the resolver error) when the manifest cannot be loaded — shared by
  /// `/cube use`, `/cube reload` and the settings-hub Cube sandbox flow.
  Future<CubeSpec?> _resolveCubeTarget(String target) async {
    try {
      final isPath = target.contains('/');
      return await CubeResolver.resolve(
        env: env,
        path: isPath ? target : null,
        name: isPath ? null : target,
        homeDir: config.homeDir,
      );
    } on ConfigException catch (error) {
      io.writeln(error.message);
      return null;
    }
  }

  /// Enforces [spec] from now on: swaps the sandbox spec, remembers
  /// [source] for `/cube reload` and restores the cache — shared by
  /// `/cube use`, `/cube reload` and the settings-hub Cube sandbox flow.
  /// [allowDegrade] is the remembered opt-in for [source]; only `/cube
  /// use` passes it, so a settings-hub selection always resets the flag
  /// and `/cube reload` can never leak a degrade into another source.
  Future<void> _activateCube(
    CubeSpec spec,
    String source, {
    bool allowDegrade = false,
  }) async {
    cubeEnv.updateSpec(spec);
    cubeSource = source;
    cubeUseAllowDegrade = allowDegrade;
    await rebuildToolAvailability();
    await _cubeRestoreQuietly(spec);
  }

  /// Leaves sandbox mode: every operation forwards untouched — shared by
  /// `/cube off` and the settings-hub Cube sandbox flow.
  Future<void> _deactivateCube() async {
    cubeEnv.clearSpec();
    await rebuildToolAvailability();
  }

  /// The current sandbox state as a short label: the active cube name or
  /// the disabled note (settings-hub row and the line-mode summary).
  /// Internal: shared across the agent_cli facade files.
  @internal
  String cubeStatusLabel() {
    final spec = cubeEnv.activeSpec;
    return spec == null ? 'disabled (full host access)' : spec.name;
  }

  /// Settings → Cube sandbox: pick disabled, one of the project's
  /// `.fah/cubes/*.yaml` manifests, or a custom path. The pick applies live
  /// through the same helpers as `/cube use`/`/cube off` and persists as
  /// the startup default (`cube:` section) in the user config.
  Future<void> startCubeSandboxFlow() async {
    final picked = await pickOption(
      'cube sandbox',
      await _cubeSandboxOptions(),
    );
    if (picked == null) return;
    if (picked == cubePickCustom) {
      final path = await askLine('cube manifest path (empty cancels): ');
      final trimmed = path?.trim() ?? '';
      if (trimmed.isEmpty) return;
      await _applyCubeSelection(trimmed);
      return;
    }
    await _applyCubeSelection(picked == _cubePickOff ? null : picked);
  }

  /// The Cube sandbox picker rows: disabled, every project manifest (the
  /// key is the relative path the default saves, the label the file stem),
  /// the built-in security-level presets, and the custom-path escape.
  Future<List<StringStringStringTriple>> _cubeSandboxOptions() async {
    final active = cubeEnv.activeSpec?.name;
    final names = await _projectCubeNames();
    return [
      (
        _cubePickOff,
        'disabled (full host access)',
        active == null ? 'current' : 'currently $active',
      ),
      if (names != null)
        for (final name in names)
          ('.fah/cubes/$name.yaml', name, 'project cube manifest'),
      for (final preset in CubePresets.all)
        (preset.id, preset.title, preset.description),
      (cubePickCustom, 'custom path...', 'enter a manifest path'),
    ];
  }

  /// Applies a Cube sandbox selection end to end: [target] null disables
  /// the sandbox, anything else resolves (name or path) and enforces it —
  /// then either way the choice persists as the startup default.
  Future<void> _applyCubeSelection(String? target) async {
    if (target == null) {
      await _deactivateCube();
      io.writeln('cube: off (full host access)');
    } else {
      final spec = await _resolveCubeTarget(target);
      if (spec == null) return;
      await _activateCube(spec, target);
      io.writeln('cube: ${spec.name} active');
    }
    await _persistCubeDefault(target);
  }

  /// Records [target] as the saved `cube:` startup default (null records
  /// `enabled: false`) through the host's persistence hook. Hosts without
  /// one (tests, web) keep the change session-only.
  Future<void> _persistCubeDefault(String? target) async {
    final persist = config.onCubeSettingsChanged;
    config.cubeSettings = target == null
        ? const CubeSettings(enabled: false)
        : CubeSettings(configPath: target);
    if (persist == null) {
      io.writeln('cube: default kept for this session only (no user config)');
      return;
    }
    await persist();
    io.writeln('cube: saved default ${target ?? '(disabled)'}');
  }

  /// Cube cache restore before the first turn — best-effort (one warning
  /// line on failure, never a blocker).
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> cubeBootRestore() async {
    final bootSpec = cubeEnv.activeSpec;
    if (bootSpec != null) await _cubeRestoreQuietly(bootSpec);
  }

  /// Cube cache save mirroring [run]'s exit path (best-effort).
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> cubeCacheSaveQuietly() async {
    final exitSpec = cubeEnv.activeSpec;
    if (exitSpec != null) {
      try {
        await CubeCacheManager(cubeEnv, exitSpec).save();
      } on Object catch (error) {
        io.writeln('cube: cache save failed: $error');
      }
    }
  }
}

/// Picker keys of the settings-hub Cube sandbox flow (cube rows are keyed
/// by their relative manifest path, so no key can collide).
const String _cubePickOff = 'off';

/// Internal: shared across the agent_cli facade files (doc-only promotion:
/// @internal trips the facade barrel's invalid_export_of_internal_element).
const String cubePickCustom = 'custom';
