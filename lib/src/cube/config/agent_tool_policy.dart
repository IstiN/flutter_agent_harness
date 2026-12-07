/// Agent-tool policy for a cube (`spec.agentTools:`): which of the HOST's
/// agent tools (`read`, `write`, `bash`, `web_search`, `task`, …) the model
/// may be offered at all — the tool-surface twin of `spec.tools`, which
/// gates the shell commands those tools run.
///
/// ```yaml
/// spec:
///   agentTools:
///     allow: [read, ls, edit, write, bash, session_search]
///     deny: [web_search]
/// ```
///
/// Entries are the host's tool availability ids (for the Fa harness: the
/// `tools:` config ids — `web_search` covers `web_fetch`, `task` covers
/// subagents, `mcp` every MCP server). A trailing `*` is a plain string
/// prefix (`mcp*`), a bare `*` matches everything.
///
/// Unlike `spec.tools`, the section is opt-in: absent (or without `allow`)
/// every tool stays available, so existing manifests keep their tool
/// surface. With `allow` only the listed tools survive; `deny` always wins.
///
/// Parsing is strict: any schema problem throws [ConfigException] naming
/// the YAML path.
library;

import 'package:yaml/yaml.dart';

import '../../exceptions.dart';

import 'tool_policy.dart';

/// The `spec.agentTools:` section: the allow/deny agent-tool id sets.
final class CubeAgentToolPolicy {
  /// Creates a policy; a null [allow] keeps every tool available.
  const CubeAgentToolPolicy({this.allow, this.deny = const {}});

  /// Tool ids the model may use; `null` = unrestricted.
  final Set<String>? allow;

  /// Tool ids always withheld, even when [allow] matches.
  final Set<String> deny;

  /// Whether the policy narrows the host's tool surface at all.
  bool get restricts => allow != null || deny.isNotEmpty;

  /// Whether the tool with availability id [id] may be offered.
  bool permits(String id) {
    if (deny.any((entry) => _matches(entry, id))) return false;
    final allowed = allow;
    return allowed == null || allowed.any((entry) => _matches(entry, id));
  }

  /// The canonical form for the cache key: `null` when unrestricted, so
  /// manifests without the section keep byte-identical keys.
  Map<String, Object?>? toCanonicalMap() => restricts
      ? {
          if (allow case final allowed?) 'allow': [...allowed]..sort(),
          'deny': [...deny]..sort(),
        }
      : null;

  static bool _matches(String entry, String id) => entry.endsWith('*')
      ? id.startsWith(entry.substring(0, entry.length - 1))
      : entry == id;

  /// Parses the `spec.agentTools:` section; `null` (absent) yields the
  /// unrestricted default.
  factory CubeAgentToolPolicy.fromYaml(Object? node) {
    if (node == null) return const CubeAgentToolPolicy();
    if (node is! YamlMap) {
      throw ConfigException(
        'cube.spec.agentTools: must be a map with optional "allow"/"deny", '
        'got ${node.runtimeType}',
      );
    }
    for (final key in node.keys) {
      if (key != 'allow' && key != 'deny') {
        throw ConfigException(
          'cube.spec.agentTools: unknown key "$key" — supported: allow, deny',
        );
      }
    }
    final allow = node['allow'];
    return CubeAgentToolPolicy(
      allow: allow == null
          ? null
          : CubeToolPolicy.parseEntries(allow, 'cube.spec.agentTools.allow'),
      deny: CubeToolPolicy.parseEntries(
        node['deny'],
        'cube.spec.agentTools.deny',
      ),
    );
  }
}
