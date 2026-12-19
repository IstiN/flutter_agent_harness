/// Tool-availability wiring for [AgentCli] (issue #19): the capability
/// map, live scope resolution (global → project → session → runtime), the
/// `/tools` command, the settings-hub Tools flow, and the MCP re-filter.
/// Extracted from `agent_cli.dart` to keep the host under the 2800-line
/// gate. Scope files are read through the (web-safe) [ExecutionEnv] like
/// `/mcp reload` reads the mcp section.
///
/// A facade library importing `agent_cli.dart`, so the extension reaches
/// the class's public/@internal surface with no other change.
library;

import 'dart:async';
import 'dart:convert';

import 'package:meta/meta.dart';
import 'package:yaml/yaml.dart';

import '../agent/agent_tool.dart';
import '../context.dart';
import '../env/execution_env.dart';
import '../exceptions.dart';
import '../model_roles/models_config.dart';
import '../prompts/prompts.g.dart' show readSqliteSectionPrompt;
import '../tools/availability.dart';
import '../tools/builtin_tools.dart';
import '../tools/decide_tool.dart';
import '../tools/generate_image.dart';
import '../tools/generate_video.dart';
import '../tools/inspect_image.dart';
import '../tools/load_modes.dart';
import '../tools/media_slot_configs.dart';
import '../tools/model_docs.dart';
import '../tools/others_tool.dart';
import '../types.dart';

import 'agent_cli.dart';
import 'pi_mode.dart';
import 'slash_args.dart';

typedef ToolsConfigStringPair = (ToolsConfig?, String?);
typedef ToolScopeToolsConfigPair = (ToolScope, ToolsConfig);

/// Per-instance state of the tools wiring (extensions cannot add fields;
/// [AgentCli] holds exactly this one object).
/// Internal: shared across the agent_cli facade files.
@internal
final class ToolsWiringState {
  /// The live GLOBAL `tools:` scope: read once from
  /// `<homeDir>/.fah/config.yaml`, then owned by `/tools ... global`
  /// (the host persists it through `onToolsConfigChanged`).
  ToolsConfig global = const ToolsConfig();
  bool globalLoaded = false;

  /// Last successfully-read project/session scopes — a broken file keeps
  /// the last good scope instead of silently falling back to empty.
  ToolsConfig project = const ToolsConfig();
  ToolsConfig session = const ToolsConfig();

  /// The LIVE vision capability (gh-1984 review thread 5): refreshed from
  /// the read auto-route's resolver by every availability rebuild, so the
  /// `inspect_image` capability and registration follow the slot a
  /// mid-session `/models set vision` sets — never contradicting the
  /// auto-route. Null until the FIRST rebuild resolves it, and the
  /// `inspect_image` capability then reports off (there is no boot-config
  /// fallback in that window) — not user-visible because the boot hook
  /// runs `rebuildToolAvailability()` during startup before any /tools
  /// or prompt can read the capability map.
  InspectImageConfig? resolvedVision;

  /// Unknown ids already warned about (warn once per distinct id).
  Set<String> warnedIds = const {};
}

/// Reads the `tools:` section of the yaml file at [path] through [env].
/// Returns `(null, null)` when the file or the section is absent,
/// `(null, message)` when the file/section is broken, else the parsed
/// config.
Future<ToolsConfigStringPair> readToolsScopeFile(
  ExecutionEnv env,
  String path,
) async {
  final text = (await env.readTextFile(path)).valueOrNull;
  if (text == null || text.trim().isEmpty) return (null, null);
  final Object? doc;
  try {
    doc = loadYaml(text);
  } on Object catch (error) {
    return (null, 'cannot parse $path: $error');
  }
  if (doc is! YamlMap) return (null, 'cannot parse $path: not a yaml map');
  final node = doc['tools'];
  if (node == null) return (const ToolsConfig(), null);
  try {
    return (ToolsConfig.fromYaml(node), null);
  } on ConfigException catch (error) {
    return (null, 'invalid tools section in $path: ${error.message}');
  }
}

/// Replaces the top-level `[key]:` block of a yaml [source] with
/// [replacement], or appends it when absent. A block is the key line plus
/// every following blank/indented line; everything else survives
/// byte-for-byte and the result stays parseable yaml.
/// Internal: shared across the agent_cli facade files.
String replaceTopLevelYamlBlock(String source, String key, String replacement) {
  final lines = source.split('\n');
  var start = -1;
  for (var i = 0; i < lines.length; i++) {
    if (lines[i].startsWith('$key:')) {
      start = i;
      break;
    }
  }
  if (start < 0) {
    final separator = source.isEmpty || source.endsWith('\n') ? '' : '\n';
    return '$source$separator$replacement\n';
  }
  var end = start + 1;
  while (end < lines.length &&
      (lines[end].isEmpty ||
          lines[end].startsWith(' ') ||
          lines[end].startsWith('\t'))) {
    end++;
  }
  return [
    ...lines.sublist(0, start),
    replacement,
    ...lines.sublist(end),
  ].join('\n');
}

/// The directory part of a posix [path].
String _dirname(String path) {
  final slash = path.lastIndexOf('/');
  return slash <= 0 ? '/' : path.substring(0, slash);
}

/// The `/tools` command, capability mapping, and live scope resolution.
extension AgentCliTools on AgentCli {
  /// Re-registers the MCP tool surface and rebuilds the prompt whenever a
  /// server connects, fails, or drops.
  /// Internal: shared across the agent_cli facade files.
  @internal
  void onMcpChanged() {
    mcp.reRegister(toolRegistry, agent, applyPromptComposition);
    // Re-apply the availability decision to the fresh MCP surface (a
    // no-op until the first rebuild produced a resolution).
    AgentCliTools(this).resyncMcpAvailability();
  }

  /// Host-specific tool name → availability id, layered over
  /// [coreToolFamilies] (whose mappings come through
  /// [toolAvailabilityIdOf]): the lsp tool carries its own id here
  /// because it is host-wired, like dap.
  static const _hostToolIds = <String, String>{
    'lsp': 'lsp',
    'working_set': 'working_set',
  };

  /// Groups the full static tool set by availability id, from the SAME
  /// instances the constructor registered. The boot hook stores this map
  /// in `toolGroupsById`; the sqlite variant swap replaces the `read`
  /// entry in place so the gate always re-registers the current variant.
  Map<String, List<AgentTool>> toolGroups() {
    final groups = <String, List<AgentTool>>{};
    for (final tool in toolRegistry.agentTools) {
      final id = _availabilityId(tool.name);
      if (id != null) groups.putIfAbsent(id, () => []).add(tool);
    }
    return groups;
  }

  /// The availability id of a registered tool name, or null when the tool
  /// carries no id (dynamic MCP tools, unknown plugin tools — always on).
  String? _availabilityId(String name) {
    if (name.startsWith('mcp__')) return null;
    if (name.startsWith('dap_')) return 'dap';
    return _hostToolIds[name] ?? toolAvailabilityIdOf(name);
  }

  /// The host wiring as capabilities: the hard floor below config.
  Map<String, ToolCapability> toolCapabilities() {
    const on = ToolCapability.available();
    // One decision for both browser ids: attached is the hard floor, so a
    // disconnected bridge disables the whole family with the same reason.
    final browserCapability = config.browserController?.attached ?? false
        ? on
        : const ToolCapability.absent(
            'no browser extension connected — run /browser connect and pair',
          );
    return {
      'read': on,
      'write': on,
      'edit': on,
      'ls': on,
      'bash': on,
      'bash_job': on,
      'sqlite': config.sqliteEngine != null
          ? on
          : const ToolCapability.absent('SQLite engine not wired by this host'),
      'lsp': config.lspConfig != null
          ? on
          : const ToolCapability.absent('language-server transport not wired'),
      'web_search': config.webSearchConfig != null
          ? on
          : const ToolCapability.absent('web search not wired'),
      'mcp': mcp.manager != null
          ? on
          : const ToolCapability.absent('no mcp: config'),
      'memory': on,
      'schedule_message': on,
      'session_search': on,
      'working_set': on,
      'ask': on,
      'request_secret': on,
      'task': on,
      'checkpoint': on,
      'rewind': on,
      // GOAL #28 (issue #2416): previously registered outside the
      // availability surface — own ids so scopes can hide them and the
      // default partition can defer them.
      'config': on,
      'compact_expand': on,
      // Capability-conditional (GOAL #28): the slot/provider predicate
      // decides registration — a missing capability is ABSENT (reason in
      // /tools), never present-and-erroring (#1079 rule). The async
      // endpoint resolvers keep resolving keys at call time; these are
      // pure configuration checks.
      'generate_image': mediaGenerationSlotCapability(
        config.modelsConfig,
        'imageGeneration',
      ),
      'generate_video': mediaGenerationSlotCapability(
        config.modelsConfig,
        'videoGeneration',
      ),
      'decide': agent.state.model.provider == 'openrouter'
          ? on
          : const ToolCapability.absent(
              'requires an OpenRouter main connection — switch with /model',
            ),
      'inspect_image': toolsWiring.resolvedVision != null
          ? on
          : const ToolCapability.absent(
              'no vision model configured — set models.slots.vision '
              '(/settings → Media models → vision) or pass --vision-model',
            ),
      'transcribe_audio': readTranscribeAvailable()
          ? on
          : const ToolCapability.absent(
              'no transcription endpoint configured — set '
              'models.slots.transcription (/settings → Media models → '
              'transcription) or pass --transcribe-model',
            ),
      // Browser floor (issue #23): the family exists only while a browser
      // controller is attached (CLI: an extension is paired on the bridge).
      // Disconnect hides both ids live with an actionable reason (AC5).
      'browser': browserCapability,
      'browser_eval': browserCapability,
      'dap': (toolGroupsById['dap']?.isNotEmpty ?? false)
          ? on
          : const ToolCapability.absent('no hub configured'),
      // Office tools are office-host-bound (issue #327 AC5): the CLI never
      // hosts Office.js — the gated row names the host that does.
      'outlook': const ToolCapability.absent(
        'available in the Outlook add-in host only',
      ),
    };
  }

  /// The live global `tools:` scope for the host's persistence; null
  /// before the first availability rebuild.
  ToolsConfig? get globalTools =>
      toolsWiring.globalLoaded ? toolsWiring.global : null;

  /// Re-reads every scope, resolves availability, and re-applies it to the
  /// live registry/prompt/executor: safe to call at any time (idempotent).
  Future<void> rebuildToolAvailability() async {
    final state = toolsWiring;
    await _reloadToolScopes(state);
    // gh-1984 (review thread 5): the media capabilities and registrations
    // follow the LIVE vision slot — refreshed from the read auto-route's
    // resolver on every pass, so a mid-session `/models set vision` is
    // reflected by the next /tools (or any availability rebuild) instead
    // of contradicting the working auto-route.
    state.resolvedVision = await _resolveLiveVisionConfig();
    _syncConditionalTools(state.resolvedVision);
    final resolution = resolveToolAvailability(
      capabilities: toolCapabilities(),
      essentialToolIds: _resolutionEssentialIds(),
      essentialNames: _resolutionEssentialNames(),
      conditionalNames: _resolutionConditionalNames(),
      mcpServerIds: _liveMcpServerIds(),
      scopes: _resolutionScopes(state),
    );
    _warnUnknownToolIds(resolution.unknownIds);
    _swapReadSqliteVariant(resolution);
    toolGate.apply(
      resolution,
      toolRegistry,
      agent,
      rebuildPrompt: applyPromptComposition,
    );
    // After apply: the stub's register/unregister must land in
    // agent.state.tools + the prompt, which apply just synced (GOAL #28).
    syncOthersTool();
    refilterMcpTools(resolution);
  }

  /// Re-reads the global (once), project, and session `tools:` scopes
  /// into the wiring state (a broken file keeps the last good scope).
  Future<void> _reloadToolScopes(ToolsWiringState state) async {
    if (!state.globalLoaded) {
      state.globalLoaded = true;
      final home = config.homeDir;
      state.global = home == null
          ? const ToolsConfig()
          : await _readScopeKeepingLastGood(
              '$home/.fah/config.yaml',
              state.global,
              'global',
            );
    }
    state.project = await _readScopeKeepingLastGood(
      '${env.cwd}/.fah/config.yaml',
      state.project,
      'project',
    );
    state.session = await _readSessionTools();
  }

  /// The resolver's essential ids/names/conditional names for the LIVE
  /// load mode (issue #680 + GOAL #2416): the default partition demotes
  /// by NAME (keep-12 essential, capability-conditional set visible,
  /// everything else deferred to `others`); the omp/pi presets keep their
  /// id-level essential sets. Enabled MCP families demote under either
  /// form (they carry the heaviest schemas).
  Set<String>? _resolutionEssentialIds() =>
      liveLoadMode == AgentLoadMode.defaultMode
      ? null
      : essentialToolIdsByLoadMode[liveLoadMode];

  Set<String>? _resolutionEssentialNames() =>
      liveLoadMode == AgentLoadMode.defaultMode
      ? essentialToolNamesByLoadMode[AgentLoadMode.defaultMode]
      : null;

  Set<String> _resolutionConditionalNames() =>
      liveLoadMode == AgentLoadMode.defaultMode
      ? conditionalCapabilityToolNames
      : const {};

  /// The manager's connected MCP servers (they demote like everyone
  /// else; servers no scope declares are enabled by default).
  List<String> _liveMcpServerIds() => [
    for (final server in mcp.manager?.toolsByServer.keys ?? const <String>[])
      server,
  ];

  /// The scope stack with each scope's live config: the wiring state's
  /// re-read scopes plus the runtime floor (pi mode pins it — issue
  /// #679: deepest scope wins per key, so the pi override turns every
  /// non-benchmark tool off and `--tools`/`FA_TOOLS`/config cannot widen
  /// a benchmark run).
  List<ToolScopeToolsConfigPair> _resolutionScopes(ToolsWiringState state) => [
    for (final scope in toolScopeStack)
      (
        scope,
        switch (scope) {
          ToolScope.global => state.global,
          ToolScope.project => state.project,
          ToolScope.session => state.session,
          ToolScope.runtime => _cubeToolClamp().mergedOver(
            piActive
                ? piToolsOverride()
                : config.runtimeTools ?? const ToolsConfig(),
          ),
          // Never reached: toolScopeStack carries no builtin floor.
          ToolScope.builtin => const ToolsConfig(),
        },
      ),
  ];

  /// The active cube's `agentTools` as the deepest runtime clamp: every
  /// tool id (and live `mcp:<server>`) the cube withholds is forced off,
  /// so no shallower scope, `--tools` or the pi override can re-enable it
  /// while the cube is active. No cube or no section → no clamp.
  ToolsConfig _cubeToolClamp() {
    final policy = cubeEnv.activeSpec?.agentTools;
    if (policy == null || !policy.restricts) return const ToolsConfig();
    return ToolsConfig(
      tools: {
        for (final id in knownToolIds)
          if (!policy.permits(id)) id: false,
        for (final server in _liveMcpServerIds())
          if (!policy.permits('mcp:$server')) 'mcp:$server': false,
      },
    );
  }

  /// Registers or unregisters the `others` discovery surface (GOAL #28,
  /// issue #2416) so the registry matches the LIVE load mode and the LIVE
  /// deferred set: present iff discovery is on for the mode
  /// ([discoveryEnabledByLoadMode] — the default partition and omp; pi is
  /// pi-mono's exact benchmark shape, discovery off, issue #679) AND at
  /// least one deferred tool exists (nothing deferred → no stub, E14; an
  /// MCP server connecting later re-loads it through the next rebuild).
  /// The tool carries no availability id, so it sits outside the gate's
  /// groups and no resolution can hide it. Called from
  /// [rebuildToolAvailability], so a mid-session mode switch syncs it.
  void syncOthersTool() {
    // The gate's tombstone pointer follows the live mode too (issue #680
    // review): only a registered discovery surface may be named in the
    // deferred tombstone.
    final agentTools = cubeEnv.activeSpec?.agentTools;
    toolGate.discoveryEnabled =
        discoveryEnabledByLoadMode[liveLoadMode] == true &&
        (agentTools == null ||
            !agentTools.restricts ||
            agentTools.permits(othersToolName));
    if (!toolGate.discoveryEnabled || toolGate.discoverableToolNames.isEmpty) {
      if (toolRegistry.contains(othersToolName)) {
        toolRegistry.unregister(othersToolName);
        agent.state.tools = toolRegistry.tools;
        applyPromptComposition();
      }
      return;
    }
    // Re-register on every rebuild with a FRESH description (issue #2416
    // review round 2): the name list shrinks as tools mount and grows when
    // an MCP server connects later — the frozen-at-registration text would
    // actively mislead the model about what is loaded. A re-registration
    // replaces the entry in place, so the gate re-serializes the current
    // variant; the AC9 wire-size pin still holds (only shrinks at boot
    // shape, grows only when the deferred set genuinely grows).
    // Unregister first: re-registering over a live name raises the
    // registry's duplicate-name warning on every rebuild (CI round 3).
    toolRegistry.unregister(othersToolName);
    toolRegistry.register(
      othersTool(
        description: _othersDescription(toolGate.discoverableToolNames),
        discoverableDocs: toolGate.discoverableDocs,
        onMount: _mountDeferred,
      ),
    );
    // The register landed after apply's state sync — reflect it.
    agent.state.tools = toolRegistry.tools;
    applyPromptComposition();
  }

  /// The `others` stub's manifest text: the live deferred names plus the
  /// load instruction (GOAL #28 AC9 — the wire-size pin is computed from
  /// this shape).
  String _othersDescription(List<String> names) =>
      'Deferred tools (not loaded): ${names.join(', ')}. Call others with '
      'tool_name to load a tool\'s full description and schema; omit '
      'tool_name to list them with one-line docs.';

  /// Mounts a deferred tool by NAME through the gate (the model sees
  /// names; the gate resolves them) and returns the I4 doc bytes — the
  /// tool's own `description` plus the compact `jsonEncode(parameters)`,
  /// the same bytes the providers serialize and the ledger's
  /// `TrajectoryToolManifestEntry` captures. Unknown, disabled, and
  /// already-mounted names each answer their pinned text and never throw
  /// (AC3, E2, E10, E16). The name→id lookup goes through the gate's live
  /// map FIRST: dynamic MCP family members (`mcp__server__tool` names)
  /// live there (noted by the re-filter), and a mount of an mcp family
  /// re-registers its noted tools through the gate's apply.
  String _mountDeferred(List<String> names) {
    final resolution = toolGate.resolution;
    if (resolution == null) {
      return 'tools: availability still loading — try /tools reload';
    }
    final results = <String>[];
    for (final name in names) {
      final id = toolGate.availabilityIdOf(name) ?? toolAvailabilityIdOf(name);
      if (id != null && !_enabledId(resolution, id)) {
        // `off` beats discovery (I3, E16): the disabled tombstone — no
        // bypass through the discovery surface.
        results.add(
          'Tool `$name` is disabled (${_disabledIdReason(resolution, id)}) '
          '— ask the user to enable it via /tools or settings.',
        );
        continue;
      }
      final tool = toolGate.originalTool(name);
      if (tool == null) {
        results.add(
          'no such deferred tool: $name; available: '
          '${toolGate.discoverableToolNames.join(', ')}',
        );
        continue;
      }
      final mounted = toolGate.mount(
        [name],
        toolRegistry,
        agent,
        rebuildPrompt: applyPromptComposition,
      );
      if (mounted.isEmpty) {
        // Already mounted (E10): docs again, no rebuild, no model_change.
        results.add('`$name` is already loaded.\n${_toolDocBytes(tool)}');
        continue;
      }
      results.add(
        'Loaded `$name` (now in the schema):\n${_toolDocBytes(tool)}',
      );
    }
    return results.join('\n');
  }

  /// GOAL #28 (issue #2416 review round 2): the deferred-mount path for a
  /// DIRECT model call to a tool the partition keeps out of the manifest.
  /// Mounts the tool live and returns it so the call proceeds natively
  /// (real name, real approval tier, real executor — I2); null keeps the
  /// plain not-found semantics for disabled, capability-absent, and
  /// unknown names (I3: `off` beats everything).
  Future<AgentTool?> resolveDeferredToolForCall(String name) async {
    final resolution = toolGate.resolution;
    if (resolution == null) return null;
    final id = toolGate.availabilityIdOf(name) ?? toolAvailabilityIdOf(name);
    if (id != null && !_enabledId(resolution, id)) return null;
    // A tool mounted EARLIER in this run has left the discoverable set —
    // but the run's in-flight context snapshot still misses it (the
    // snapshot copies state.tools at run start). Resolve through the LIVE
    // REGISTRY membership first — registry presence = mounted and
    // enabled (issue #2416 CI round 3, second-rewind probe). The gate's
    // originalTool() is NOT enough here: it hands back unmounted tools,
    // whose calls would die on the executor's deferred tombstone.
    final Tool? live = toolRegistry.tools
        .where((t) => t.name == name)
        .firstOrNull;
    if (live != null) return live as AgentTool;
    if (toolGate.discoverableToolNames.isEmpty) return null;
    if (!toolGate.discoverableToolNames.contains(name)) return null;
    _mountDeferred([name]);
    return toolGate.originalTool(name);
  }

  /// The I4 doc bytes of [tool]: its `description` plus the compact
  /// `jsonEncode(parameters)` — the same bytes the providers serialize
  /// and the ledger's manifest entry captures.
  String _toolDocBytes(AgentTool tool) =>
      '${tool.description}\n${jsonEncode(tool.parameters)}';

  /// Whether availability [id] is enabled under [resolution] — the gate's
  /// own rule, replicated for the disabled tombstone (the gate's
  /// per-server MCP map governs `mcp:<server>` families).
  bool _enabledId(ToolAvailabilityResolution resolution, String id) {
    const mcpPrefix = 'mcp:';
    final resolved = resolution.byId[id];
    if (resolved != null) return resolved.enabled;
    if (id.startsWith(mcpPrefix)) {
      final server = id.substring(mcpPrefix.length);
      final declared = resolution.mcpServers[server];
      if (declared != null) return declared;
      return resolution.byId['mcp']?.enabled ?? true;
    }
    return true;
  }

  /// The disabled tombstone's why-text for [id]: the per-id reason, else
  /// the aggregate `mcp` reason (the kill-switch), else a config-disabled
  /// fallback for per-server disables.
  String _disabledIdReason(ToolAvailabilityResolution resolution, String id) {
    return resolution.byId[id]?.reason ??
        resolution.byId['mcp']?.reason ??
        'disabled by config';
  }

  /// Reads [path]; a broken file prints one warning and keeps [cached]
  /// (the last good scope) instead of silently falling back to empty.
  Future<ToolsConfig> _readScopeKeepingLastGood(
    String path,
    ToolsConfig cached,
    String scopeLabel,
  ) async {
    final (read, error) = await readToolsScopeFile(env, path);
    if (error != null) {
      io.writeln(
        'tools: $error — $scopeLabel scope ignored, keeping last good',
      );
      return cached;
    }
    return read ?? const ToolsConfig();
  }

  /// The session scope file: `.tools/<sessionId>.yaml` next to the
  /// session's JSONL (the encoded-cwd directory is shared by every session
  /// of a workspace, so the file MUST be keyed by session id — a flat
  /// tools.yaml would leak one session's overrides into every other
  /// session of the same project). Root `tools:` map. An absent session
  /// resets the scope to empty.
  String? _sessionToolsPath() {
    final activeSession = session;
    if (activeSession == null) return null;
    final metadata = activeSession.cachedMetadata;
    if (metadata == null) return null;
    return '${_dirname(metadata.path)}/.tools/${metadata.id}.yaml';
  }

  Future<ToolsConfig> _readSessionTools() async {
    final path = _sessionToolsPath();
    if (path == null) return toolsWiring.session = const ToolsConfig();
    return toolsWiring.session = await _readScopeKeepingLastGood(
      path,
      toolsWiring.session,
      'session',
    );
  }

  /// Warns once per distinct unknown id (AC5: non-fatal).
  void _warnUnknownToolIds(Set<String> ids) {
    final fresh = ids.difference(toolsWiring.warnedIds);
    for (final id in fresh) {
      io.writeln('tools: unknown tool id "$id" in tools: config — ignored');
    }
    if (fresh.isNotEmpty) {
      toolsWiring.warnedIds = {...toolsWiring.warnedIds, ...fresh};
    }
  }

  /// Whether the registered `read` tool is currently the sqlite variant.
  bool _readToolIsSqlite(List<AgentTool> group) =>
      group.first.description.contains(readSqliteSectionPrompt);

  /// The live vision-slot resolver for the `read` tool (gh-1984): the
  /// host-provided resolver wins; without one the boot config is the
  /// capability. Both read-tool construction sites (wireAgentCore and the
  /// sqlite swap) must ride the SAME resolver.
  Future<InspectImageConfig?> Function() get _readVisionResolver =>
      config.visionResolver ?? (() async => config.visionConfig);

  /// Whether `transcribe_audio` is registered — steers the audio read
  /// note. Same rule for both read-tool construction sites.
  /// Internal: shared across the agent_cli facade files.
  @internal
  bool Function() get readTranscribeAvailable =>
      config.transcribeAvailable ?? (() => config.transcribeConfig != null);

  /// The default /cost sink for the read auto-route (gh-1984 AC2): the
  /// host's sink wins; without one the CLI's usage meter takes the
  /// side-call (tokens + cost, no turn bump). Both read-tool construction
  /// sites (wireAgentCore and the sqlite swap) must ride the SAME sink —
  /// the swap site reading the raw config field dropped the default and
  /// untracked every post-swap auto-route.
  /// Internal: shared across the agent_cli facade files.
  @internal
  void Function(Usage usage)? get readOnImageUsage =>
      config.onImageInspectUsage ?? (sideUsage) => usage.addSideCall(sideUsage);

  /// The live vision capability for the availability pass (gh-1984 review
  /// thread 5): the SAME resolver the read auto-route rides, resolved once
  /// per rebuild. A failed slot read resolves to null — /tools stays
  /// honest about the capability and the next read degrades per AC6.
  Future<InspectImageConfig?> _resolveLiveVisionConfig() async {
    try {
      return await _readVisionResolver();
    } on Object {
      return null;
    }
  }

  /// Keeps the CONDITIONAL tool registrations in step with the live
  /// capabilities (GOAL #28, issue #2416; gh-1984 review thread 5 for the
  /// `inspect_image` origin): a mid-session slot set/remove or `/model`
  /// provider switch must not leave a conditional tool registered while
  /// its capability says off — or unregistered while it says on. Same
  /// pattern as the sqlite read swap: (un)register here, keep the group
  /// map aligned for the gate and the /tools listing. Driven by every
  /// availability rebuild (settings save, `/models set|remove`,
  /// `/model`, `/provider`, `/tools reload`).
  void _syncConditionalTools(InspectImageConfig? visionConfig) {
    // inspect_image (gh-1984): the read auto-route re-resolves the slot
    // per read; registration follows the same live slot. The boot path's
    // sink (host_agent_wiring.dart) rides along — a live-registered tool
    // reports its spend to /cost exactly like a boot-registered one.
    final inspectRegistered = toolRegistry.contains('inspect_image');
    final inspectWanted = visionConfig != null;
    if (inspectWanted != inspectRegistered) {
      if (inspectWanted) {
        final tool = inspectImageTool(
          coreToolEnv,
          visionConfig,
          onUsage: readOnImageUsage,
        );
        toolRegistry.register(tool);
        toolGroupsById['inspect_image'] = [tool];
      } else {
        toolRegistry.unregister('inspect_image');
        toolGroupsById.remove('inspect_image');
      }
    }
    // generate_image / generate_video (GOAL #28): the same live-sync
    // pattern over the media slots — pure configuration checks (the async
    // resolvers keep resolving keys at call time).
    _syncOneConditionalTool(
      'generate_image',
      wanted: mediaGenerationSlotCapability(
        config.modelsConfig,
        'imageGeneration',
      ).present,
      build: () => generateImageTool(
        env: coreToolEnv,
        modelsConfig: config.modelsConfig,
        mainBaseUrl: () => agent.state.model.baseUrl,
        mainModelId: () => agent.state.model.id,
        mainApiKey: () => apiKey,
        resolveKey: resolveMediaKey,
      ),
    );
    _syncOneConditionalTool(
      'generate_video',
      wanted: mediaGenerationSlotCapability(
        config.modelsConfig,
        'videoGeneration',
      ).present,
      build: () => generateVideoTool(
        env: coreToolEnv,
        modelsConfig: config.modelsConfig,
        mainBaseUrl: () => agent.state.model.baseUrl,
        mainModelId: () => agent.state.model.id,
        mainApiKey: () => apiKey,
        resolveKey: resolveMediaKey,
      ),
    );
    // Per-model llms.txt docs (issue #347): the LLM reads real request
    // fields/enums before passing custom `parameters` to the media tools.
    _syncOneConditionalTool(
      'model_docs',
      wanted:
          mediaGenerationSlotCapability(
            config.modelsConfig,
            'videoGeneration',
          ).present ||
          mediaGenerationSlotCapability(
            config.modelsConfig,
            'imageGeneration',
          ).present,
      build: () => modelDocsTool(
        resolve: (category, override) =>
            _resolveModelDocsTarget(category, override),
      ),
    );
    // decide (GOAL #28): the call-time provider gate in decide_tool.dart
    // becomes the registration predicate — the same live source, so the
    // registration can never contradict the call-time refusal.
    _syncOneConditionalTool(
      'decide',
      wanted: agent.state.model.provider == 'openrouter',
      build: () => decideTool(
        mainBaseUrl: () => agent.state.model.baseUrl,
        mainProviderKind: () => agent.state.model.provider,
        mainApiKey: () => apiKey,
      ),
    );
  }

  /// Resolves the llms.txt target for [category] from the configured media
  /// slot, applying an optional per-call model override.
  Future<ModelDocsTarget?> _resolveModelDocsTarget(
    ModelDocsCategory category,
    String? override,
  ) => resolveModelDocsTarget(
    modelsConfig: config.modelsConfig,
    category: category,
    override: override,
    mainBaseUrl: agent.state.model.baseUrl,
    mainModelId: agent.state.model.id,
    mainApiKey: apiKey,
    resolveKey: resolveMediaKey,
  );

  /// Aligns ONE conditional tool's registration with [wanted]: registers
  /// [build]'s instance when missing, unregisters when surplus. Idempotent.
  void _syncOneConditionalTool(
    String name, {
    required bool wanted,
    required AgentTool Function() build,
  }) {
    final registered = toolRegistry.contains(name);
    if (wanted == registered) return;
    if (wanted) {
      final tool = build();
      toolRegistry.register(tool);
      toolGroupsById[name] = [tool];
    } else {
      toolRegistry.unregister(name);
      toolGroupsById.remove(name);
    }
  }

  /// Swaps the registered `read` tool when the sqlite decision flipped:
  /// same shared snapshot store (hashline anchors recorded by either
  /// variant validate for `edit`), same env, only the description and the
  /// engine change. The gh-1984 media params ride along so the swapped
  /// variant keeps the auto-route and the audio/video notes.
  void _swapReadSqliteVariant(ToolAvailabilityResolution resolution) {
    final wantSqlite = resolution.byId['sqlite']?.enabled ?? false;
    final group = toolGroupsById['read'];
    if (group == null || group.isEmpty) return;
    if (wantSqlite == _readToolIsSqlite(group)) return;
    final fresh = readFileTool(
      coreToolEnv,
      snapshots: snapshotStore,
      model: () => agent.state.model,
      sqlite: wantSqlite ? config.sqliteEngine : null,
      vision: _readVisionResolver,
      onImageUsage: readOnImageUsage,
      mediaFileReadNotes: config.mediaFileReadNotes,
      transcribeAvailable: readTranscribeAvailable,
    );
    toolRegistry.unregister('read');
    toolRegistry.register(fresh);
    group[0] = fresh;
  }

  /// Re-filters the dynamic MCP surface against [resolution]: disabled
  /// servers get their tools unregistered (and their names noted so the
  /// gate tombstones them), re-enabled servers get their tools registered
  /// straight from the manager — no server restart (AC13). Under a load
  /// preset (issue #680) an ENABLED-but-demoted family stays OUT of the
  /// schema until mounted: allowed to connect is not the same as loaded.
  void refilterMcpTools(ToolAvailabilityResolution resolution) {
    // pi mode (issue #679): the benchmark surface carries no MCP tools —
    // every server is filtered off no matter what the availability
    // resolution says, so a late-arriving server can never widen the run
    // (its tools still tombstone via noteHiddenNames below).
    bool allows(String server) => piActive
        ? false
        : resolution.mcpServers[server] ??
              (resolution.byId['mcp']?.enabled ?? true);
    mcp.serverFilter = allows;
    final manager = mcp.manager;
    if (manager != null) {
      for (final entry in manager.toolsByServer.entries) {
        final tools = entry.value;
        // Note names AND instances: the gate's hiding/tombstoning, the
        // others listing/docs, and a later mount all read them.
        toolGate.noteFamilyTools('mcp:${entry.key}', tools);
        final show =
            allows(entry.key) && toolGate.familyVisible('mcp:${entry.key}');
        if (show) {
          toolRegistry.registerAll([
            for (final tool in tools)
              if (!toolRegistry.contains(tool.name)) tool,
          ]);
        } else {
          for (final tool in tools) {
            toolRegistry.unregister(tool.name);
          }
        }
      }
    }
    sweepPiSurface();
    agent.state.tools = toolRegistry.tools;
    applyPromptComposition();
  }

  /// The pi surface sweep (issue #679): tools registered OUTSIDE the
  /// availability groups (`config`, `task_resume`, `compact_expand`) are
  /// not known ids the gate could hide — sweep the registry back to the
  /// 4-tool surface. Runs on every MCP refilter AND on JS-extension tool
  /// deltas (`syncExtTools` registers straight into the registry and
  /// would otherwise bypass the pin).
  /// Internal: shared across the agent_cli facade files.
  @internal
  void sweepPiSurface() {
    if (!piActive) return;
    for (final tool in toolRegistry.tools.toList()) {
      if (!piToolIds.contains(tool.name)) {
        toolRegistry.unregister(tool.name);
      }
    }
  }

  /// Re-applies availability to the fresh MCP surface after a server
  /// connect/fail/drop: the default mode re-filters through the standing
  /// resolution (cheap — byte-identical REG); under a load preset the
  /// late server must RE-RESOLVE (issue #680): the demotion covers the
  /// live server set, so the fresh family enters discoverableIds instead
  /// of leaking its schemas into every request.
  void resyncMcpAvailability() {
    final resolution = toolGate.resolution;
    if (resolution == null) return;
    if (liveLoadMode == AgentLoadMode.defaultMode) {
      refilterMcpTools(resolution);
    } else {
      unawaited(rebuildToolAvailability());
    }
  }

  /// `/tools [enable|disable <id> [global|project|session]|reload]`.
  ///
  /// Dispatch only — each branch body lives in its own CC≤2 helper (the
  /// `/skills` pattern).
  @internal
  Future<void> toolsSlash(String rest) async {
    final (:sub, :args) = splitSlashArgs(rest);
    switch (sub) {
      case '':
        _toolsList();
      case 'reload':
        await rebuildToolAvailability();
        io.writeln('tools: availability reloaded');
      case 'enable' || 'disable':
        await _toolsToggleSlash(sub == 'enable', args);
      default:
        io.writeln(
          'unknown /tools subcommand: $sub (try enable, disable, reload)',
        );
    }
  }

  /// The `/tools` listing: one line per known id with its approval tier,
  /// state (loaded · deferred — mount with `others` or `tools: {id: on}` ·
  /// off with the reason), deciding scope, and the `others` row (GOAL #28
  /// AC7).
  void _toolsList() {
    final resolution = toolGate.resolution;
    if (resolution == null) {
      io.writeln('tools: availability still loading — try /tools reload');
      return;
    }
    io.writeln('tool             tier   state     scope    reason');
    for (final id in knownToolIds) {
      io.writeln(_toolsListLine(id, resolution.byId[id]!));
    }
    final stub = toolRegistry.lookup(othersToolName);
    io.writeln(
      '${othersToolName.padRight(16)} ${(stub?.tier.name ?? '-').padRight(6)} '
      '${(toolGate.discoveryEnabled ? 'on' : 'off').padRight(9)} '
      'builtin  discovery surface (GOAL #2416)',
    );
  }

  String _toolsListLine(String id, ResolvedToolAvailability availability) {
    final tools = toolGroupsById[id] ?? const <AgentTool>[];
    final tier = tools.isEmpty ? '-' : tools.first.tier.name;
    final resolution = toolGate.resolution;
    final deferred =
        resolution != null &&
        availability.enabled &&
        (resolution.discoverableIds.contains(id) ||
            (coreToolFamilies[id]?.any(resolution.discoverableNames.contains) ??
                false));
    final state = !availability.enabled
        ? 'off'
        : deferred
        ? 'deferred'
        : 'loaded';
    return '${id.padRight(16)} ${tier.padRight(6)} '
            '${state.padRight(9)} '
            '${availability.scope.name.padRight(8)} ${availability.reason ?? ''}'
        .trimRight();
  }

  Future<void> _toolsToggleSlash(bool enable, List<String> args) async {
    if (args.isEmpty) {
      io.writeln(
        'usage: /tools ${enable ? 'enable' : 'disable'} <id> '
        '[global|project|session]',
      );
      return;
    }
    await _applyToolsToggle(
      enable,
      args.first,
      args.length > 1 ? args[1] : 'project',
    );
  }

  /// Persists the toggle to [scope], then re-resolves availability. A
  /// failed/unwritable target leaves the live state untouched.
  Future<void> _applyToolsToggle(bool enable, String id, String scope) async {
    final persisted = switch (scope) {
      'project' => await _persistProjectTools(id, enable),
      'session' => await _persistSessionTools(id, enable),
      'global' => await _persistGlobalTools(id, enable),
      _ => null,
    };
    if (persisted == null) {
      io.writeln('unknown scope: $scope (try global, project, session)');
      return;
    }
    if (!persisted) return;
    await rebuildToolAvailability();
    io.writeln('tools: ${enable ? 'enabled' : 'disabled'} $id (scope: $scope)');
  }

  Future<bool> _persistProjectTools(String id, bool enabled) {
    return _mergeToolsIntoFile(
      '${env.cwd}/.fah/config.yaml',
      'project',
      id,
      enabled,
    );
  }

  Future<bool> _persistSessionTools(String id, bool enabled) async {
    final path = _sessionToolsPath();
    if (path == null) {
      io.writeln('tools: no active session — session scope unavailable');
      return false;
    }
    return _mergeToolsIntoFile(path, 'session', id, enabled);
  }

  /// The global scope is host-owned: the CLI updates its live view and the
  /// executable persists it through `onToolsConfigChanged`.
  Future<bool> _persistGlobalTools(String id, bool enabled) async {
    final state = toolsWiring;
    state.global = ToolsConfig(tools: {...state.global.tools, id: enabled});
    state.globalLoaded = true;
    final hook = config.onToolsConfigChanged;
    if (hook == null) {
      io.writeln(
        'tools: no persistence hook — global change kept for this session',
      );
      return true;
    }
    await hook();
    return true;
  }

  /// Merges `id: enabled` into the `tools:` section of the yaml file at
  /// [path] (surgical top-level block rewrite; other sections survive
  /// byte-for-byte) and writes it back. Prints an error and returns false
  /// — leaving the file untouched — when the file is broken or unwritable.
  Future<bool> _mergeToolsIntoFile(
    String path,
    String scopeLabel,
    String id,
    bool enabled,
  ) async {
    final source = (await env.readTextFile(path)).valueOrNull;
    var current = const ToolsConfig();
    if (source != null && source.trim().isNotEmpty) {
      final (read, error) = await readToolsScopeFile(env, path);
      if (error != null) {
        io.writeln('tools: cannot merge $scopeLabel scope — $error');
        return false;
      }
      current = read ?? const ToolsConfig();
    }
    final updated = ToolsConfig(tools: {...current.tools, id: enabled});
    final body = updated.toYaml();
    final next = (source == null || source.trim().isEmpty)
        ? body
        : replaceTopLevelYamlBlock(source, 'tools', body);
    if (await env.writeFile(path, '$next\n') is Err) {
      io.writeln('tools: could not write $path');
      return false;
    }
    return true;
  }

  /// The settings-hub row and `/settings` summary label: the live on/off
  /// balance.
  /// Internal: shared across the agent_cli facade files.
  @internal
  String toolsStatusLabel() {
    final resolution = toolGate.resolution;
    if (resolution == null) return 'availability pending';
    final on = resolution.byId.values
        .where((decision) => decision.enabled)
        .length;
    return '$on of ${resolution.byId.length} tools available';
  }

  /// The settings-hub Tools flow: pick a tool, flip it, pick the scope to
  /// persist in (project default) — loops until cancelled or done.
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> toolsSettingsFlow() async {
    for (;;) {
      final id = await pickOption('tools — pick a tool', [
        for (final id in knownToolIds) (id, id, _toolsEntryDetail(id)),
        ('done', 'Done', ''),
      ]);
      if (id == null || id == 'done') return;
      final action = await pickOption('tools — $id', [
        ('enable', 'Enable', 'offer the tool to the model again'),
        ('disable', 'Disable', 'hide it and tombstone calls'),
      ]);
      if (action == null || action == 'done') return;
      final scope = await pickOption('tools — $action $id in', [
        ('project', 'Project', '${env.cwd}/.fah/config.yaml'),
        ('session', 'Session', 'this session only'),
        ('global', 'Global', '~/.fah/config.yaml'),
      ]);
      if (scope == null) return;
      await _applyToolsToggle(action == 'enable', id, scope);
    }
  }

  String _toolsEntryDetail(String id) {
    final decision = toolGate.resolution?.byId[id];
    if (decision == null) return '';
    if (!decision.enabled) return 'off (${decision.reason})';
    final resolution = toolGate.resolution!;
    final deferred =
        resolution.discoverableIds.contains(id) ||
        (coreToolFamilies[id]?.any(resolution.discoverableNames.contains) ??
            false);
    return deferred
        ? 'deferred — mount with others or tools: {$id: on}'
        : 'on (${decision.scope.name})';
  }
}

/// Resolves a per-model llms.txt target from the configured media slot.
@internal
Future<ModelDocsTarget?> resolveModelDocsTarget({
  required ModelsConfig? modelsConfig,
  required ModelDocsCategory category,
  required String? override,
  required String mainBaseUrl,
  required String mainModelId,
  required String mainApiKey,
  required Future<String?> Function(String name) resolveKey,
}) async {
  final model = (override ?? '').trim();
  switch (category) {
    case ModelDocsCategory.video:
      final endpoint = await resolveVideoGenerationEndpoint(
        modelsConfig,
        mainBaseUrl: mainBaseUrl,
        mainModelId: mainModelId,
        mainApiKey: mainApiKey,
        resolveKey: (name) => resolveKey(name),
      );
      if (endpoint == null) return null;
      return ModelDocsTarget(
        baseUrl: endpoint.baseUrl,
        modelId: model.isNotEmpty ? model : endpoint.modelId,
        apiKey: endpoint.apiKey,
      );
    case ModelDocsCategory.image:
      final endpoint = await resolveImageGenerationEndpoint(
        modelsConfig,
        mainBaseUrl: mainBaseUrl,
        mainModelId: mainModelId,
        mainApiKey: mainApiKey,
        resolveKey: (name) => resolveKey(name),
      );
      if (endpoint == null) return null;
      return ModelDocsTarget(
        baseUrl: endpoint.baseUrl,
        modelId: model.isNotEmpty ? model : endpoint.modelId,
        apiKey: endpoint.apiKey,
      );
    case ModelDocsCategory.speech:
    case ModelDocsCategory.music:
      return null;
  }
}
