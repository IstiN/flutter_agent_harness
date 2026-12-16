// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:convert';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';

typedef ToolScopeToolsConfigPair = (ToolScope, ToolsConfig);

/// Owns the capability-gated tool availability wiring for one agent
/// (issue #19): the shared [toolAvailabilityIdOf] name→id resolution, the
/// capability floor
/// derived from the actual wiring, the [ToolAvailabilityGate] over the
/// initial tool set, and the apply/re-apply cycle — the tool list and
/// prompt update without a restart.
///
/// Persistence (the [ToolsAvailabilityStore] write) and change
/// notification stay with the owning [AgentService]; this class only
/// mutates its [config] and re-applies it.
class AgentToolAvailability {
  /// Builds the gate from the INITIAL tool set (the full wiring, before
  /// anything is hidden): tools grouped by id via [toolAvailabilityIdOf] — the
  /// gate's originals — plus the capability floor, then applies
  /// [initialConfig]. Idempotent thereafter.
  ///
  /// [registry] is `null` for services built around a pre-constructed
  /// [Agent] (tests): availability still resolves, but the registry is not
  /// re-synced on toggle (the caller owns it).
  AgentToolAvailability({
    required Agent agent,
    required Iterable<Tool> tools,
    required bool onDevice,
    required this.registry,
    required this.rebuildPrompt,
    ToolsConfig initialConfig = const ToolsConfig(),
    // yaml scope entries under the runtime one (issue #1078): user
    // `~/.fah/config.yaml` (global) + project `.fah/config.yaml`
    // (project) — the app-UI store stays the runtime scope above them
    // (E1: explicit choice wins, yaml fills the gaps).
    List<ToolScopeToolsConfigPair> configScopes = const [],
    AgentLoadMode loadMode = AgentLoadMode.defaultMode,
    // ignore: prefer_initializing_formals — private fields, public params
  }) : _agent = agent,
       _config = initialConfig,
       // ignore: prefer_initializing_formals
       _configScopes = configScopes,
       // ignore: prefer_initializing_formals
       _loadMode = loadMode,
       // ignore: prefer_initializing_formals
       _onDevice = onDevice,
       // The construction-time wiring, computed ONCE — the same list the
       // capability floor falls back to on the no-registry test path.
       _wiredTools = tools.whereType<AgentTool>().toList() {
    final agentTools = _wiredTools;
    _capabilities = _capabilitiesFor(agentTools, onDevice: onDevice);
    final toolsById = <String, List<AgentTool>>{};
    for (final tool in agentTools) {
      final id = toolAvailabilityIdOf(tool.name);
      if (id != null) toolsById.putIfAbsent(id, () => []).add(tool);
    }
    _gate = ToolAvailabilityGate(toolsById: toolsById);
    // Load-mode discovery surface (GOAL #28, issue #2416): the default
    // partition and omp keep the `others` path live, pi keeps the exact
    // benchmark shape. Registered only when something is actually
    // deferred — nothing deferred means no stub.
    _gate.discoveryEnabled = discoveryEnabledByLoadMode[_loadMode] ?? false;
    // Tombstones calls to disabled tools even when the model names one.
    agent.toolExecutor = _gate.wrapExecutor(agent.toolExecutor);
    _apply();
  }

  /// Keeps the `others` registration in step with the live deferred set
  /// (GOAL #28): present iff discovery is on AND at least one deferred
  /// tool exists. Mounting returns the I4 doc bytes — the tool's own
  /// description plus the compact parameter schema.
  void _syncOthersTool() {
    final registry = this.registry;
    if (registry == null) return;
    if (!_gate.discoveryEnabled || _gate.discoverableToolNames.isEmpty) {
      if (registry.contains(othersToolName)) {
        registry.unregister(othersToolName);
        _agent.state.tools = registry.tools;
        rebuildPrompt();
      }
      return;
    }
    // Re-register with a FRESH description on every rebuild (issue #2416
    // review round 2): the deferred name list tracks mounts and late MCP
    // connects; a re-registration replaces the entry in place.
    // Unregister first — re-registering over a live name raises the
    // registry's duplicate-name warning on every rebuild (CI round 3).
    if (registry.contains(othersToolName)) {
      registry.unregister(othersToolName);
    }
    final names = _gate.discoverableToolNames;
    registry.register(
      othersTool(
        description:
            'Deferred tools (not loaded): ${names.join(', ')}. Call others '
            'with tool_name to load a tool\'s full description and schema; '
            'omit tool_name to list them with one-line docs.',
        discoverableDocs: _gate.discoverableDocs,
        onMount: (requested) {
          final results = <String>[];
          for (final name in requested) {
            final tool = _gate.originalTool(name);
            if (tool == null) {
              results.add(
                'no such deferred tool: $name; available: '
                '${_gate.discoverableToolNames.join(', ')}',
              );
              continue;
            }
            final doc = '${tool.description}\n${jsonEncode(tool.parameters)}';
            final mounted = _gate.mount(
              [name],
              registry,
              _agent,
              rebuildPrompt: rebuildPrompt,
            );
            results.add(
              mounted.isEmpty
                  ? '`$name` is already loaded.\n$doc'
                  : 'Loaded `$name` (now in the schema):\n$doc',
            );
          }
          return results.join('\n');
        },
      ),
    );
    // The register landed after apply's state sync — reflect it.
    _agent.state.tools = registry.tools;
    rebuildPrompt();
  }

  /// The live registry the resolution re-applies to; `null` on the
  /// pre-constructed-[Agent] path (tests).
  final ToolRegistry? registry;

  /// Refreshes the provider-facing prompt after a re-apply.
  final void Function() rebuildPrompt;

  final Agent _agent;
  ToolsConfig _config;
  final List<(ToolScope, ToolsConfig)> _configScopes;
  final AgentLoadMode _loadMode;
  late final ToolAvailabilityGate _gate;
  Map<String, ToolCapability> _capabilities = const {};

  /// Platform marker the capability floor re-derivation needs (gh-2653:
  /// the floor refreshes when a late-gated family installs).
  final bool _onDevice;

  /// The wiring at construction (the no-registry test path has no live
  /// registry to re-read from).
  final List<AgentTool> _wiredTools;

  /// Late originals retained independently of the live registry. Deferred or
  /// user-disabled dynamic families are unregistered by the gate, so deriving
  /// their capability from the registry alone would make them disappear from
  /// the availability projection on the next refresh.
  final _lateTools = <String, AgentTool>{};

  /// Explicit availability ids for product custom tools whose names are not
  /// part of a host-agnostic prefix family (for example `aiin_tools`).
  final _lateAvailabilityIds = <String, String>{};

  /// gh-2653: dynamic absent reasons for registration-driven readiness —
  /// a family whose capability follows a runtime transition (the Office
  /// bridge) publishes its pending/unavailable note here instead of the
  /// static host-absence reason.
  final Map<String, String> _absentReasonOverrides = {};

  /// Sets (or clears with null) the dynamic absent reason for [id] and
  /// re-applies. Idempotent no-op when unchanged.
  void setAbsentReasonOverride(String id, String? reason) {
    if (reason == null) {
      if (!_absentReasonOverrides.containsKey(id)) return;
      _absentReasonOverrides.remove(id);
    } else {
      if (_absentReasonOverrides[id] == reason) return;
      _absentReasonOverrides[id] = reason;
    }
    _refreshCapabilities();
  }

  /// gh-2653: installs a late-gated tool family (the outlook.* surface
  /// after `Office.onReady` fires). Registers every tool missing from the
  /// live registry (exactly-once), ADOPTS the family into the gate (the
  /// user toggle and tombstones must govern it exactly like
  /// construction-time wiring), then re-derives the capability floor and
  /// re-applies — availability, prompt and the agent tool snapshot all
  /// move in one apply (a persisted `outlook: false` stays off, E7).
  void registerLateTools(Iterable<AgentTool> tools, {String? availabilityId}) {
    final target = registry;
    if (target == null) return;
    final adopted = <String, List<AgentTool>>{};
    for (final tool in tools) {
      if (!target.contains(tool.name)) {
        target.register(tool);
      }
      final id = availabilityId ?? toolAvailabilityIdOf(tool.name);
      if (id != null) {
        adopted.putIfAbsent(id, () => []).add(tool);
        _lateTools[tool.name] = tool;
        if (availabilityId != null) {
          _lateAvailabilityIds[tool.name] = availabilityId;
        }
      }
    }
    for (final MapEntry(key: id, value: family) in adopted.entries) {
      _gate.adoptLateTools(id, family);
    }
    _refreshCapabilities();
  }

  /// Removes one late tool after its live capability disappeared. The gate
  /// forgets the adopted original as well as the live registry entry, so a
  /// later availability apply cannot resurrect a stale endpoint. Returns
  /// whether a tracked late tool was removed.
  bool unregisterLateTool(String name) {
    final tool = _lateTools.remove(name);
    if (tool == null) return false;
    final id =
        _lateAvailabilityIds.remove(name) ?? toolAvailabilityIdOf(tool.name);
    registry?.unregister(name);
    if (id != null) _gate.removeLateTools(id, [name]);
    _refreshCapabilities();
    return true;
  }

  /// Whether a late-gated family [id] has been adopted into the gate
  /// (gh-2680 diagnostics) — true once its late install ran, even while
  /// the user's toggle hides it from the live schema. See
  /// [ToolAvailabilityGate.hasFamily].
  bool hasLateFamily(String id) => _gate.hasFamily(id);

  /// Re-derives the capability floor from the live registry (or the
  /// construction-time wiring on the pre-constructed-agent path) and
  /// re-applies.
  void _refreshCapabilities() {
    // The live registry is already filtered by the gate: deferred/disabled
    // construction-time tools are absent from it. Keep BOTH original sets as
    // the capability floor, otherwise the first late Host API registration
    // makes those tools permanently impossible to mount or re-enable.
    // Registry entries win same-name replacement stubs; late originals win
    // their own mounted copies without duplicating the capability input.
    final byName = <String, AgentTool>{
      for (final tool in _wiredTools) tool.name: tool,
      for (final tool
          in registry?.tools.whereType<AgentTool>() ?? const <AgentTool>[])
        tool.name: tool,
      for (final tool in _lateTools.values) tool.name: tool,
    };
    final current = byName.values.toList(growable: false);
    _capabilities = _capabilitiesFor(
      current,
      onDevice: _onDevice,
      absentReasonOverrides: _absentReasonOverrides,
      availabilityIds: _lateAvailabilityIds,
    );
    _apply();
  }

  /// The user's per-tool availability choices (the app twin of the CLI
  /// `tools:` section; persisted via `ToolsAvailabilityStore`).
  ToolsConfig get config => _config;

  /// The availability decision per known tool id (capabilities + config).
  Map<String, ResolvedToolAvailability> get availability => _resolve().byId;

  /// Switches one tool's availability and re-applies the resolution to the
  /// live registry. Returns `false` when the resolved intent already
  /// matches [enabled] (no-op). An absent capability stays off (the hard
  /// floor); persistence is the caller's job.
  bool setEnabled(String id, bool enabled) {
    // The RESOLVED intent decides the no-op (issue #1078 E1): a yaml
    // `tools:` scope can shadow the runtime default, so `_config.tools[
    // id] ?? true` alone would wrongly skip a flip back to visible.
    if ((_resolve().byId[id]?.enabled ?? true) == enabled) return false;
    _config = ToolsConfig(tools: {..._config.tools, id: enabled});
    _apply();
    return true;
  }

  /// The resolved availability decision for the current config + wiring.
  /// The full scope stack: yaml global < project < the app-UI runtime
  /// store (deepest wins per key), with the load mode's essential pin +
  /// discovery surface (issue #1078 AC2/E4). GOAL #28 (issue #2416): the
  /// default partition demotes by NAME (keep-12 essential,
  /// capability-conditional set visible); omp/pi keep their id-level
  /// presets.
  ToolAvailabilityResolution _resolve() => resolveToolAvailability(
    capabilities: _capabilities,
    scopes: [..._configScopes, (ToolScope.runtime, _config)],
    essentialToolIds: _loadMode == AgentLoadMode.defaultMode
        ? null
        : essentialToolIdsByLoadMode[_loadMode],
    essentialNames: _loadMode == AgentLoadMode.defaultMode
        ? essentialToolNamesByLoadMode[AgentLoadMode.defaultMode]
        : null,
    conditionalNames: _loadMode == AgentLoadMode.defaultMode
        ? conditionalCapabilityToolNames
        : const {},
  );

  /// GOAL #28 (issue #2416 review round 2): the deferred-mount path for a
  /// DIRECT model call to a tool the partition keeps out of the manifest.
  /// Mounts live and returns the tool so the call proceeds natively; null
  /// (no registry, no resolution, disabled, unknown) keeps not-found.
  Future<AgentTool?> resolveDeferredToolForCall(String name) async {
    final registry = this.registry;
    final resolution = _gate.resolution;
    if (registry == null || resolution == null) return null;
    // A tool mounted earlier in this run left the discoverable set, but
    // the run's in-flight context snapshot still misses it — resolve
    // through the LIVE registry first (issue #2416 CI round 3).
    final Tool? live = registry.tools.where((t) => t.name == name).firstOrNull;
    if (live != null) return live as AgentTool;
    if (_gate.discoverableToolNames.isEmpty) return null;
    if (!_gate.discoverableToolNames.contains(name)) return null;
    final mounted = _gate.mount(
      [name],
      registry,
      _agent,
      rebuildPrompt: rebuildPrompt,
    );
    final tool = _gate.originalTool(name);
    if (mounted.isNotEmpty && tool != null) {
      // The mount landed after apply's state sync — reflect it.
      _agent.state.tools = registry.tools;
      rebuildPrompt();
    }
    return tool;
  }

  /// Re-applies the availability resolution to the live registry and
  /// recomposes the prompt. No-op without a registry.
  void _apply() {
    final registry = this.registry;
    if (registry == null) return;
    _gate.apply(_resolve(), registry, _agent, rebuildPrompt: rebuildPrompt);
    // After apply: a stub register/unregister must land in
    // agent.state.tools + the prompt, which apply just synced (GOAL #28).
    _syncOthersTool();
  }
}

/// The media-generation ids that are simply not wired on the on-device
/// (JS) engine.
const _onDeviceAbsentTools = {
  'web_search',
  'inspect_image',
  'transcribe_audio',
  'generate_image',
  'generate_video',
};

/// Why the app cannot wire [id] — CLI-only transports and desktop-only
/// engines (exact ids; `checkpoint`/`rewind` share a reason; office
/// tools register only inside the Outlook add-in host, issue #327 AC5).
/// An id missing here reads as the generic "not wired by this host".
const _absentToolReasons = <String, String>{
  'sqlite': 'requires the FFI SQLite engine — not available in the app sandbox',
  'lsp': 'language-server process transport is CLI-only',
  'mcp': 'MCP servers connect through the CLI harness',
  'dap': 'DAP hub transport is CLI-only',
  'checkpoint': 'checkpointing is CLI-only',
  'rewind': 'checkpointing is CLI-only',
  'outlook': 'available in the Outlook add-in host only',
};

/// Why the app cannot wire [id] — structural facts about this host.
String _absentToolReason(String id, {required bool onDevice}) {
  if (onDevice && _onDeviceAbsentTools.contains(id)) {
    return 'not available on-device';
  }
  return _absentToolReasons[id] ?? 'not wired by this host';
}

/// Builds the capability floor for every known id from the ACTUAL tool
/// wiring: an id is present iff at least one of its tools was registered.
/// [absentReasonOverrides] replaces the static absence reason per id
/// (gh-2653: pending/unavailable Office readiness must not claim host
/// absence).
Map<String, ToolCapability> _capabilitiesFor(
  Iterable<AgentTool> tools, {
  required bool onDevice,
  Map<String, String> absentReasonOverrides = const {},
  Map<String, String> availabilityIds = const {},
}) {
  String reason(String id) =>
      absentReasonOverrides[id] ?? _absentToolReason(id, onDevice: onDevice);
  final wired = <String>{
    for (final tool in tools)
      ?(availabilityIds[tool.name] ?? toolAvailabilityIdOf(tool.name)),
  };
  final ids = <String>{...knownToolIds, ...wired};
  return {
    for (final id in ids)
      id: wired.contains(id)
          ? const ToolCapability.available()
          : ToolCapability.absent(reason(id)),
  };
}
