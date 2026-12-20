/// Capability-gated tool availability: the pure decision layer for the
/// per-scope `tools:` configuration (issue #19).
///
/// Three concerns, strictly separated:
///
/// - [ToolsConfig] — one scope's `tools:` section (yaml parse/serialize,
///   JSON envelope for app-store/CLI interchange).
/// - [resolveToolAvailability] — merges the scope stack (shallow→deep:
///   global, project, session, runtime) with the host's per-tool
///   [ToolCapability]s into a [ToolAvailabilityResolution]: what is
///   enabled, where the decision came from, and why anything is off.
/// - [parseToolsSpec] — the `--tools` flag / `FA_TOOLS` env CSV twin.
///
/// Rules encoded here: a missing host capability can never be overridden
/// by config (`builtin` wins); config can only turn present tools off
/// (deeper scope wins per key); unknown ids are collected non-fatally in
/// [ToolAvailabilityResolution.unknownIds] (warnings are the caller's
/// job, not the parser's). Warnings happen at resolution, not parse.
///
/// Pure Dart: no `dart:io`. The gate that applies a resolution to a live
/// [ToolRegistry]/[Agent] lives in `availability_gate.dart`.
library;

import 'package:yaml/yaml.dart';

import '../exceptions.dart';

typedef ToolScopeToolsConfigPair = (ToolScope, ToolsConfig);
typedef DiscoverableIdsDiscoverableNames = ({
  Set<String> discoverableIds,
  Set<String> discoverableNames,
});
typedef ToolsTokenParse = (String, bool);

/// Where a tool decision can come from: the scope stack, ordered from the
/// shallowest (broadest) to the harness's platform default.
///
/// [ToolScope.builtin] is the platform's own decision — the default tool
/// wiring and the hard capability floor. Precedence in
/// [resolveToolAvailability] follows the order of the `scopes` list
/// (shallow→deep), not this enum's declaration order.
enum ToolScope { runtime, session, project, global, builtin }

/// Tool ids the harness knows about, including aggregate families
/// (`mcp`, `bash_job`) and per-host optionals (`dap`, `generate_video`).
/// The `web_search` id is itself a family: it gates BOTH the
/// `web_search` and `web_fetch` tools (no standalone `web_fetch` key).
///
/// Configuration may additionally use `mcp:<server>` keys for per-server
/// MCP granularity; those are not part of this set.
const knownToolIds = <String>{
  'read',
  'write',
  'edit',
  'ls',
  'bash',
  'bash_job',
  'lsp',
  'web_search',
  'sqlite',
  'mcp',
  'memory',
  'schedule_message',
  'session_search',
  'working_set',
  'ask',
  'request_secret',
  'obligations',
  'task',
  'checkpoint',
  'rewind',
  'generate_image',
  'generate_video',
  'model_docs',
  'inspect_image',
  'transcribe_audio',
  'dap',

  /// Session settings (GOAL #28, issue #2416): own id so a scope can hide
  /// the tool and the default partition can defer it.
  'config',

  /// Compaction expand (GOAL #28): own id — previously registered outside
  /// the availability surface entirely.
  'compact_expand',

  /// Structured decisions (GOAL #28): own id — the capability is
  /// conditional (an OpenRouter main connection), so the resolver must see
  /// it to keep it out of the manifest when the capability is absent.
  'decide',

  /// The office-host-bound outlook family (issue #89, visibility #327):
  /// the tools register only inside the Outlook add-in host; every other
  /// surface lists the family as a gated row with the add-in-only reason
  /// instead of staying silent.
  'outlook',

  /// The browser family (issue #23) plus `browser_eval` as its own id:
  /// JS evaluation can be disabled alone (the reverse index resolves a
  /// name that IS an availability id to itself, never to the family).
  'browser',
  'browser_eval',

  /// The on-device automation family (issue #622): `mobile.launch` +
  /// `mobile.logs`. Present wherever an Android app host wires the mobile
  /// driver (both store and god flavors); other hosts stay absent.
  'mobile',

  /// The accessibility/media-projection automation surface (god flavor
  /// only): hierarchy, tap/swipe/text, screenshot. The store flavor gates
  /// it with the sideload reason instead of hiding the capability.
  'mobile_automation',

  /// The Shizuku shell bridge (god flavor, user opt-in). Present at the
  /// floor in god; without a running Shizuku the tool answers the named
  /// `Shizuku not running` error at runtime.
  'mobile_shell',
};

/// The scope stack in resolution precedence order, shallow→deep: global,
/// project, session, runtime. Hosts building a
/// [resolveToolAvailability] `scopes:` list map over this instead of
/// hand-writing the quadruple. [ToolScope.builtin] is the implicit
/// capability floor and never a list entry.
const toolScopeStack = <ToolScope>[
  ToolScope.global,
  ToolScope.project,
  ToolScope.session,
  ToolScope.runtime,
];

/// The canonical host-agnostic availability-id → member tool-NAMES table:
/// aggregate families map several registered tool names onto one `tools:`
/// id. Singletons are single-entry sets so every consumer treats the
/// shape uniformly. Host-specific ids — `lsp`, `sqlite`, `mcp` (plus
/// `mcp:<server>`), and `dap` — stay host-wired: dynamic tool-name
/// prefixes (`dap_*`, `mcp__*`) cannot live in a static name table.
const coreToolFamilies = <String, Set<String>>{
  'read': {'read'},
  'write': {'write'},
  'edit': {'edit'},
  'ls': {'ls'},
  'bash': {'bash'},
  'bash_job': {'bash_job'},
  'web_search': {'web_search', 'web_fetch'},
  'memory': {
    'memory_add',
    'memory_preview',
    'memory_search',
    'memory_list',
    'memory_update',
    'memory_merge',
    'memory_delete',
  },
  'schedule_message': {'schedule_message'},
  'ask': {'ask'},
  'request_secret': {'request_secret'},
  'obligations': {'obligation_mark_done'},
  'session_search': {'session_search'},
  'task': {
    'task',
    'task_cancel',
    'task_status',
    'task_observe',
    'task_send',
    'task_resume',
    'agent_directory',
    'reply',
    'agent_message',
  },
  'checkpoint': {'checkpoint'},
  'rewind': {'rewind'},

  /// GOAL #28 (issue #2416): the resolver must see every deferred
  /// candidate — previously `config`/`compact_expand` were registered
  /// outside the availability surface and `task_resume` had no id.
  'config': {'config'},
  'compact_expand': {'compact_expand'},
  'decide': {'decide'},
  'generate_image': {'generate_image'},
  'generate_video': {'generate_video'},
  'model_docs': {'model_docs'},
  'transcribe_audio': {'transcribe_audio'},
  'inspect_image': {'inspect_image'},
  'browser': {
    'browser_navigate',
    'browser_tabs',
    'browser_switch_tab',
    'browser_click',
    'browser_type',
    'browser_press_key',
    'browser_select',
    'browser_read_dom',
    // Membership informational only — the reverse index resolves
    // browser_eval to its own id (below), so `tools: {browser: false}`
    // never hides eval; disable it separately.
    'browser_eval',
    'browser_screenshot',
    'browser_wait_for',
  },
  'browser_eval': {'browser_eval'},
  'outlook': {
    'outlook.read_current_item',
    'outlook.read_attachment',
    'outlook.insert_draft_body',
  },

  /// On-device automation (issue #622). Three ids over one tool contract:
  /// the tier decides which pass the capability floor — store keeps
  /// launch/logs, god adds the accessibility surface and the Shizuku
  /// shell. The app wires the floor; `resolveToolAvailability` does the
  /// rest, and gated tools surface the honest sideload reason (#327
  /// lesson: never silent).
  'mobile': {'mobile.launch', 'mobile.logs'},
  'mobile_automation': {
    'mobile.hierarchy',
    'mobile.tap',
    'mobile.swipe',
    'mobile.text',
    'mobile.screenshot',
  },
  'mobile_shell': {'mobile.shell'},
};

/// Reverse index of [coreToolFamilies]: member tool name → availability
/// id. Lazily built once by Dart's top-level-final semantics.
final _toolIdByName = <String, String>{
  for (final MapEntry(key: id, value: names) in coreToolFamilies.entries)
    for (final name in names)
      // A name that is itself an availability id resolves to its OWN id
      // (the singleton rule; keeps browser_eval off the browser family's
      // key) — the family listing never hijacks it.
      name: name == id || coreToolFamilies.containsKey(name) ? name : id,
};

final _hostApiToolNamePattern = RegExp(
  r'^hostapi\.([a-z][a-z0-9_]{0,31})\.[a-z0-9_]+$',
);

/// The availability id gating [toolName], or null when the name is
/// outside every host-agnostic family (unknown names, host-specific
/// tools, dynamic MCP tools). Swagger host tools use
/// `hostapi.<namespace>.<operation>`: their namespace is the dynamic
/// family id, so `others` groups them and one user toggle governs the
/// whole generated surface without a hard-coded operation list.
String? toolAvailabilityIdOf(String toolName) {
  final direct = _toolIdByName[toolName];
  if (direct != null) return direct;
  final host = _hostApiToolNamePattern.firstMatch(toolName);
  return host?.group(1);
}

/// Prefix of the flattened per-server MCP keys (`mcp:<server>`).
const _mcpPrefix = 'mcp:';

/// One scope's `tools:` section: tool id → user intent.
///
/// Keys are flat tool ids from [knownToolIds], plus `mcp:<server>` keys
/// for per-server MCP granularity — the raw yaml shape
/// `tools: {mcp: {my-server: false}}` normalizes to the flat key
/// `mcp:my-server` at parse time. Unknown ids are accepted here; warning
/// about them happens at resolution.
final class ToolsConfig {
  /// Tool id (or `mcp:<server>`) → user intent for that tool.
  final Map<String, bool> tools;

  /// Creates a config from an already-normalized [tools] map.
  const ToolsConfig({this.tools = const {}});

  /// Whether this scope declares no tool intent at all.
  bool get isEmpty => tools.isEmpty;

  /// Merges this (deeper) config over [shallower]: the receiver wins per
  /// key; keys the receiver does not mention fall back to [shallower].
  ToolsConfig mergedOver(ToolsConfig shallower) =>
      ToolsConfig(tools: {...shallower.tools, ...tools});

  /// Parses one scope's `tools:` yaml node.
  ///
  /// `null` yields an empty config. Strict: a non-map node or a
  /// non-boolean value throws [ConfigException] — fallback policy (skip
  /// the section, warn, abort) belongs to the caller. A nested `mcp:` map
  /// flattens to `mcp:<server>` keys; a plain boolean `mcp:` value stays
  /// the aggregate `mcp` id.
  static ToolsConfig fromYaml(Object? node) {
    if (node == null) return const ToolsConfig();
    if (node is! YamlMap) {
      throw ConfigException('tools must be a map, got: ${node.runtimeType}');
    }
    return ToolsConfig(tools: _parseToolsEntries(node));
  }

  /// Serializes a `tools:` block: flat keys sorted, `mcp:<server>` keys
  /// rendered as a nested `mcp:` map. An empty config serializes to `''`.
  String toYaml() {
    if (isEmpty) return '';
    final buffer = StringBuffer('tools:');
    for (final key in _flatKeys.toList()..sort()) {
      buffer.write('\n  $key: ${tools[key]}');
    }
    final servers =
        tools.keys
            .where((key) => key.startsWith(_mcpPrefix))
            .map((key) => key.substring(_mcpPrefix.length))
            .toList()
          ..sort();
    if (servers.isNotEmpty) {
      buffer.write('\n  mcp:');
      for (final server in servers) {
        buffer.write('\n    $server: ${tools['$_mcpPrefix$server']}');
      }
    }
    return buffer.toString();
  }

  /// Keys that are neither aggregate-`mcp` nor `mcp:<server>`.
  Iterable<String> get _flatKeys =>
      tools.keys.where((key) => !key.startsWith(_mcpPrefix));

  /// JSON envelope for the app store + CLI/app interchange:
  /// `{"tools": {"<id>": bool}}`. Corrupt input throws [ConfigException];
  /// the caller decides the fallback.
  Map<String, dynamic> toJson() => {'tools': Map<String, dynamic>.of(tools)};

  /// Restores a config from [toJson]'s envelope. Strict like [fromYaml].
  static ToolsConfig fromJson(Object? json) {
    if (json == null) return const ToolsConfig();
    if (json is! Map) {
      throw ConfigException(
        'tools envelope must be a map, got: ${json.runtimeType}',
      );
    }
    final toolsNode = json['tools'];
    if (toolsNode == null) return const ToolsConfig();
    if (toolsNode is! Map) {
      throw ConfigException(
        '"tools" must be a map, got: ${toolsNode.runtimeType}',
      );
    }
    return ToolsConfig(tools: _parseToolsEntries(toolsNode));
  }
}

/// Shared entry parser for the yaml node and the JSON envelope (both are
/// plain `Map`s once the outer type gate has passed): flattens the nested
/// `mcp:` map and enforces boolean values.
Map<String, bool> _parseToolsEntries(Map<Object?, Object?> node) {
  final tools = <String, bool>{};
  for (final entry in node.entries) {
    _parseToolEntry(entry, tools);
  }
  return tools;
}

void _parseToolEntry(
  MapEntry<Object?, Object?> entry,
  Map<String, bool> tools,
) {
  final key = entry.key;
  if (key is! String) {
    throw ConfigException(
      '"tools" keys must be strings, got: ${key.runtimeType}',
    );
  }
  final value = entry.value;
  if ((key == 'webFetch' || key == 'webSearch') && value is Map) {
    _validateWebToolEntry(key, value);
    return;
  }
  if (key == 'mcp' && value is Map) {
    _parseMcpEntries(value, tools);
    return;
  }
  if (value is! bool) {
    throw ConfigException('"tools.$key" must be a boolean');
  }
  tools[key] = value;
}

void _validateWebToolEntry(String key, Map<Object?, Object?> value) {
  final url = value['url'];
  if (url is! String || url.trim().isEmpty) {
    throw ConfigException('"tools.$key.url" must be a non-empty string');
  }
}

void _parseMcpEntries(Map<Object?, Object?> value, Map<String, bool> tools) {
  for (final serverEntry in value.entries) {
    final server = serverEntry.key;
    if (server is! String) {
      throw ConfigException(
        '"tools.mcp" keys must be strings, got: ${server.runtimeType}',
      );
    }
    if (serverEntry.value is! bool) {
      throw ConfigException('"tools.mcp.$server" must be a boolean');
    }
    tools['$_mcpPrefix$server'] = serverEntry.value as bool;
  }
}

/// A tool family's host-side capability: whether the current platform/wiring
/// can actually provide the tool at all.
///
/// Capability is the hard floor: absent tools stay disabled no matter what
/// configuration asks for.
final class ToolCapability {
  /// Whether the host can provide this tool.
  final bool present;

  /// Machine-readable why-not, when [present] is false.
  final String? absentReason;

  /// The host wires this tool up.
  const ToolCapability.available() : present = true, absentReason = null;

  /// The host cannot provide this tool; [reason] explains why.
  const ToolCapability.absent(String reason)
    : present = false,
      absentReason = reason;
}

/// The availability decision for one tool id.
final class ResolvedToolAvailability {
  /// Whether the tool should be registered and offered to the model.
  final bool enabled;

  /// Where the winning decision came from: [ToolScope.builtin] when the
  /// capability decided (or nothing did), otherwise the scope of the
  /// winning config intent.
  final ToolScope scope;

  /// Machine-readable why-disabled: the capability's absent reason, or
  /// `disabled by <scope name>`. `null` when enabled.
  final String? reason;

  /// Whether the host can provide the tool at all.
  final bool capabilityPresent;

  /// Creates a decision.
  const ResolvedToolAvailability({
    required this.enabled,
    required this.scope,
    required this.capabilityPresent,
    this.reason,
  });
}

/// The full resolution of every known tool id against a scope stack.
final class ToolAvailabilityResolution {
  /// Decision per resolvable id — every id in [knownToolIds], plus dynamic
  /// families supplied in the capability floor (such as a hostapi namespace),
  /// including ids the host does not wire (absent `not wired by this host`).
  final Map<String, ResolvedToolAvailability> byId;

  /// Config ids outside [knownToolIds] and the dynamic capability ids
  /// (non-fatal; the caller warns).
  final Set<String> unknownIds;

  /// Per-server MCP availability (keyed without the `mcp:` prefix): the
  /// union of `mcp:<server>` keys across scopes, deepest wins. Servers
  /// absent from every scope default to `true` at the consumer; a merged
  /// `mcp: false` kill-switch forces every declared value to `false`.
  final Map<String, bool> mcpServers;

  /// Enabled ids hidden from the schema by the active load mode (issue
  /// #680): discoverable, mountable on demand through the gate. Static
  /// tool ids and `mcp:<server>` family ids alike — the card's
  /// discoverable set explicitly includes mcp__*. A discoverable id is NOT
  /// disabled: [ResolvedToolAvailability.enabled] stays true and only the
  /// gate's mount state decides visibility.
  ///
  /// Under the default partition (GOAL #28: [essentialToolIds] null,
  /// [essentialNames] given) this carries only the id-level families the
  /// name table cannot express — `mcp:<server>` and host-wired ids without
  /// a [coreToolFamilies] entry (`dap`, `sqlite`) — while static tools
  /// demote per NAME into [discoverableNames].
  final Set<String> discoverableIds;

  /// Enabled tool NAMES hidden from the schema by the default partition
  /// (GOAL #28, issue #2416): an enabled tool defers iff its name is
  /// outside the essential keep-12 ([essentialToolNamesByLoadMode]), the
  /// capability-conditional set ([conditionalCapabilityToolNames]), and
  /// no scope standing-mounts its id (`tools: {id: on}`). Family ids whose
  /// members split (`memory`, `task`/`reply`) resolve per name. Empty
  /// under the omp/pi id-level presets.
  final Set<String> discoverableNames;

  /// Creates a resolution.
  const ToolAvailabilityResolution({
    required this.byId,
    this.unknownIds = const {},
    this.mcpServers = const {},
    this.discoverableIds = const {},
    this.discoverableNames = const {},
  });
}

/// Resolves the scope stack against the host's capabilities.
///
/// [scopes] lists `(scope, config)` pairs shallow→deep (global, project,
/// session, runtime); the deepest scope mentioning a key wins. Capability
/// absence is the hard floor: such ids stay disabled at [ToolScope.builtin]
/// even when a scope force-enables them. Present capabilities are on by
/// default and only config can turn them off. Unknown ids are collected in
/// [ToolAvailabilityResolution.unknownIds] without failing.
///
/// [essentialToolIds] is the active load-mode preset (issue #680, the
/// omp/pi id-level presets): when set, every ENABLED id outside it —
/// static tool ids AND enabled `mcp:<server>` families — demotes to
/// discoverable (see [ToolAvailabilityResolution.discoverableIds]).
///
/// [essentialNames] is the default partition (GOAL #28, issue #2416):
/// when set, every ENABLED tool whose NAME is outside it (and outside
/// [conditionalNames]) demotes per name into
/// [ToolAvailabilityResolution.discoverableNames]; family-less ids
/// (`dap`, `sqlite`) and `mcp:<server>` families demote at id level. A
/// scope's explicit `tools: {id: on}` is a standing mount under either
/// form: the user asked for the tool, the partition only curates the
/// default. [mcpServerIds] names the live MCP servers (the manager's
/// connected set): servers no scope declares are enabled by default, so
/// the resolver cannot see them without this — they demote like everyone
/// else.
ToolAvailabilityResolution resolveToolAvailability({
  required Map<String, ToolCapability> capabilities,
  required List<ToolScopeToolsConfigPair> scopes,
  Set<String>? essentialToolIds,
  Set<String>? essentialNames,
  Set<String> conditionalNames = const {},
  Iterable<String> mcpServerIds = const [],
}) {
  // Capability ids extend the static taxonomy with dynamic families (for
  // example hostapi.<namespace>.* tools). Their ids must participate in
  // intent collection and byId resolution together: otherwise a persisted
  // namespace toggle stays "unknown" and the gate's default-on fallback
  // makes the late family impossible to disable.
  final resolvableIds = <String>{...knownToolIds, ...capabilities.keys};
  final (:intent, :intentScope, :unknownIds, :mcpServers) = _collectToolIntents(
    scopes,
    resolvableIds,
  );

  final byId = <String, ResolvedToolAvailability>{
    for (final id in resolvableIds)
      id: _resolveKnownTool(id, capabilities[id], intent, intentScope),
  };

  _applyMcpKillSwitch(intent, mcpServers);
  final (:discoverableIds, :discoverableNames) = _resolveLoadModeDemotion(
    byId: byId,
    intent: intent,
    mcpServers: mcpServers,
    essentialToolIds: essentialToolIds,
    essentialNames: essentialNames,
    conditionalNames: conditionalNames,
    mcpServerIds: mcpServerIds,
  );
  return ToolAvailabilityResolution(
    byId: byId,
    unknownIds: unknownIds,
    mcpServers: mcpServers,
    discoverableIds: discoverableIds,
    discoverableNames: discoverableNames,
  );
}

/// The `tools: {mcp: off}` kill-switch: an aggregate MCP disable switches
/// every live server off (the deepest-scope intent won the flat map).
void _applyMcpKillSwitch(
  Map<String, bool> intent,
  Map<String, bool> mcpServers,
) {
  if (intent['mcp'] != false) return;
  for (final server in mcpServers.keys.toList()) {
    mcpServers[server] = false;
  }
}

/// The demoted sets: discoverable ids and names under the load-mode
/// partition (issues #680 + #2416). Under a preset an enabled tool
/// outside the essential set becomes discoverable — UNLESS a scope
/// explicitly enabled it (`tools: {id: on}` is a standing mount: the
/// user asked for the tool, the preset only curates the default). The
/// essential set is pinned: nothing in the scope stack can demote it,
/// and an explicit `off` still disables it exactly as before. A disabled
/// or capability-absent tool is in neither the schema nor the discovery
/// listing (`off` beats demotion, #2416 I3). No preset at all → nothing
/// demotes (the defaultMode default is byte-identical pre-#680).
DiscoverableIdsDiscoverableNames _resolveLoadModeDemotion({
  required Map<String, ResolvedToolAvailability> byId,
  required Map<String, bool> intent,
  required Map<String, bool> mcpServers,
  required Set<String>? essentialToolIds,
  required Set<String>? essentialNames,
  required Set<String> conditionalNames,
  required Iterable<String> mcpServerIds,
}) {
  final discoverableIds = <String>{};
  final discoverableNames = <String>{};
  if (essentialToolIds == null && essentialNames == null) {
    return (
      discoverableIds: discoverableIds,
      discoverableNames: discoverableNames,
    );
  }
  if (essentialToolIds != null) {
    // Id-level presets (omp/pi): whole ids demote.
    discoverableIds.addAll(_idLevelDemotions(byId, essentialToolIds, intent));
  }
  if (essentialNames != null) {
    // Name-level partition (default mode): family members split per name
    // (`memory_add`/`memory_search` stay; preview/list/update/merge/delete
    // defer; `reply` stays in the
    // deferred `task` family). Family-less ids (`dap`, `sqlite`) demote at
    // id level unless the id itself is an essential name (`lsp`).
    discoverableIds.addAll(
      _familylessIdDemotions(byId, essentialNames, intent),
    );
    // The capability-conditional names ([conditionalNames]) stay visible
    // without a mount when present.
    discoverableNames.addAll(
      _nameLevelDemotions(byId, essentialNames, conditionalNames, intent),
    );
  }
  // MCP families demote at id level (issue #680 — the card lists mcp__*
  // among the discoverable; #2416 keeps the rule under the default
  // partition): the heaviest tool schemas are the feature's whole point.
  discoverableIds.addAll(
    _mcpFamilyDemotions(mcpServerIds, mcpServers, byId, intent),
  );
  return (
    discoverableIds: discoverableIds,
    discoverableNames: discoverableNames,
  );
}

/// Id-level preset demotions (omp/pi): every ENABLED id outside the
/// essential set demotes, unless a scope explicitly enabled it (a
/// standing mount).
Set<String> _idLevelDemotions(
  Map<String, ResolvedToolAvailability> byId,
  Set<String> essentialToolIds,
  Map<String, bool> intent,
) {
  return {
    for (final entry in byId.entries)
      if (entry.value.enabled &&
          !essentialToolIds.contains(entry.key) &&
          intent[entry.key] != true)
        entry.key,
  };
}

/// Family-less id demotions under the name-level partition: ids with no
/// `coreToolFamilies` entry (`dap`, `sqlite`) demote at id level unless
/// the id itself is an essential name. A scope's explicit `on` is a
/// standing mount.
Set<String> _familylessIdDemotions(
  Map<String, ResolvedToolAvailability> byId,
  Set<String> essentialNames,
  Map<String, bool> intent,
) {
  return {
    for (final entry in byId.entries)
      if (entry.value.enabled &&
          intent[entry.key] != true &&
          coreToolFamilies[entry.key] == null &&
          !essentialNames.contains(entry.key))
        entry.key,
  };
}

/// Family-member name demotions under the name-level partition: each
/// demoted id contributes its non-essential, non-conditional member
/// NAMES (the capability-conditional set stays visible without a mount
/// when present).
Set<String> _nameLevelDemotions(
  Map<String, ResolvedToolAvailability> byId,
  Set<String> essentialNames,
  Set<String> conditionalNames,
  Map<String, bool> intent,
) {
  final discoverableNames = <String>{};
  for (final entry in byId.entries) {
    if (!entry.value.enabled || intent[entry.key] == true) continue;
    final family = coreToolFamilies[entry.key];
    if (family == null) continue;
    for (final name in family) {
      if (!essentialNames.contains(name) && !conditionalNames.contains(name)) {
        discoverableNames.add(name);
      }
    }
  }
  return discoverableNames;
}

/// MCP family demotions: every live server family not explicitly kept in
/// the schema demotes to `mcp:<server>`. The same standing-mount rule
/// applies: an explicit per-server `tools: {mcp:<server>: on}` or an
/// aggregate `tools: {mcp: on}` keeps the family in the schema. Presets
/// never carry mcp ids, and a disabled family (declared off, or the
/// mcp:false kill-switch above) fails the enabled check — disable stays
/// disable, not demotion.
Set<String> _mcpFamilyDemotions(
  Iterable<String> mcpServerIds,
  Map<String, bool> mcpServers,
  Map<String, ResolvedToolAvailability> byId,
  Map<String, bool> intent,
) {
  if (intent['mcp'] == true) return const {};
  return {
    for (final server in {...mcpServerIds, ...mcpServers.keys})
      if ((mcpServers[server] ?? byId['mcp']?.enabled ?? true) &&
          mcpServers[server] != true)
        'mcp:$server',
  };
}

/// The collected scope intents: per-tool on/off wishes with the deepest
/// scope that declared them, unknown ids, and MCP server overrides.
typedef _ToolIntents = ({
  Map<String, bool> intent,
  Map<String, ToolScope> intentScope,
  Set<String> unknownIds,
  Map<String, bool> mcpServers,
});

/// Flattens the scope stack (shallow→deep; the deepest mention wins) into
/// per-tool intents, separating MCP server overrides and unknown ids.
_ToolIntents _collectToolIntents(
  List<ToolScopeToolsConfigPair> scopes,
  Set<String> resolvableIds,
) {
  final intent = <String, bool>{};
  final intentScope = <String, ToolScope>{};
  final unknownIds = <String>{};
  final mcpServers = <String, bool>{};
  for (final (scope, config) in scopes) {
    for (final MapEntry(key: id, value: enabled) in config.tools.entries) {
      if (id.startsWith(_mcpPrefix)) {
        mcpServers[id.substring(_mcpPrefix.length)] = enabled;
      } else if (resolvableIds.contains(id)) {
        intent[id] = enabled;
        intentScope[id] = scope;
      } else {
        unknownIds.add(id);
      }
    }
  }
  return (
    intent: intent,
    intentScope: intentScope,
    unknownIds: unknownIds,
    mcpServers: mcpServers,
  );
}

/// Resolves one known tool id: capability absence is the hard floor,
/// present capabilities default on and only a declared scope turns them
/// off.
ResolvedToolAvailability _resolveKnownTool(
  String id,
  ToolCapability? capability,
  Map<String, bool> intent,
  Map<String, ToolScope> intentScope,
) {
  if (capability == null || !capability.present) {
    return ResolvedToolAvailability(
      enabled: false,
      scope: ToolScope.builtin,
      capabilityPresent: false,
      reason: capability?.absentReason ?? 'not wired by this host',
    );
  }
  final declared = intent.containsKey(id);
  final enabled = !declared || intent[id]!;
  return ResolvedToolAvailability(
    enabled: enabled,
    scope: declared ? intentScope[id]! : ToolScope.builtin,
    capabilityPresent: true,
    reason: enabled ? null : 'disabled by ${intentScope[id]!.name}',
  );
}

/// Parses the `--tools` flag / `FA_TOOLS` env CSV spec:
/// `'web_search=off,dap=off,mcp:my-server=on'`.
///
/// Values accept `on`/`off`/`true`/`false`, case-insensitively; tokens are
/// trimmed. An empty string yields an empty config. A malformed token
/// throws [ConfigException] naming it.
ToolsConfig parseToolsSpec(String csv) {
  final trimmed = csv.trim();
  if (trimmed.isEmpty) return const ToolsConfig();
  final tools = <String, bool>{};
  for (final raw in trimmed.split(',')) {
    final token = raw.trim();
    if (token.isEmpty) continue;
    final (id, enabled) = _parseToolsToken(token);
    tools[id] = enabled;
  }
  return ToolsConfig(tools: tools);
}

/// Parses one `id=value` token; throws [ConfigException] naming [token]
/// when the id or the value is malformed.
ToolsTokenParse _parseToolsToken(String token) {
  final separator = token.indexOf('=');
  final id = separator < 0 ? '' : token.substring(0, separator).trim();
  final value = separator < 0
      ? ''
      : token.substring(separator + 1).trim().toLowerCase();
  final enabled = _parseToolsEnabled(value);
  if (id.isEmpty || enabled == null) {
    throw ConfigException('invalid tools spec token: "$token"');
  }
  return (id, enabled);
}

/// `on`/`true` → true, `off`/`false` → false (case handled by the
/// caller's lower-casing), anything else → null (malformed).
bool? _parseToolsEnabled(String value) => switch (value) {
  'on' || 'true' => true,
  'off' || 'false' => false,
  _ => null,
};
