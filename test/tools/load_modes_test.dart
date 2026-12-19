/// Pure load-mode tests (issue #680 L1): preset definitions, label
/// round-trips, resolution precedence (flag > env > config), the
/// ArgumentError on a typo'd env/config label, and the demotion rule at
/// the availability layer (an enabled non-essential id becomes
/// discoverable; essentials are pinned; an explicit scope `on` is a
/// standing mount; an explicit `off` still disables).
library;

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

void main() {
  group('preset definitions (issue #680)', () {
    test('pi keeps the 4-tool file+shell base', () {
      expect(essentialToolIdsByLoadMode[AgentLoadMode.pi], {
        'read',
        'write',
        'edit',
        'bash',
      });
    });

    test('omp keeps the card draft base and working_set', () {
      expect(essentialToolIdsByLoadMode[AgentLoadMode.omp], {
        'read',
        'write',
        'edit',
        'bash',
        'ls',
        'task',
        'ask',
        'working_set',
      });
    });

    test('every essential id is a known tool id', () {
      for (final ids in essentialToolIdsByLoadMode.values) {
        for (final id in ids) {
          expect(knownToolIds, contains(id), reason: 'preset id $id');
        }
      }
    });

    test('labels round-trip through agentLoadModeFromLabel', () {
      for (final mode in AgentLoadMode.values) {
        expect(agentLoadModeFromLabel(mode.label), mode);
      }
      expect(agentLoadModeLabels, [
        for (final mode in AgentLoadMode.values) mode.label,
      ]);
      expect(agentLoadModeFromLabel(null), isNull);
      expect(agentLoadModeFromLabel(''), isNull);
      expect(agentLoadModeFromLabel('nope'), isNull);
    });
  });

  group('resolveAgentLoadMode precedence (flag > env > config)', () {
    test('nothing set → default mode', () {
      expect(resolveAgentLoadMode(), AgentLoadMode.defaultMode);
      expect(
        resolveAgentLoadMode(envMode: '', configMode: ''),
        AgentLoadMode.defaultMode,
      );
    });

    test('flag wins over env and config', () {
      expect(
        resolveAgentLoadMode(
          flagOmp: true,
          envMode: 'default',
          configMode: 'default',
        ),
        AgentLoadMode.omp,
      );
    });

    test('env wins over config', () {
      expect(
        resolveAgentLoadMode(envMode: 'pi', configMode: 'omp'),
        AgentLoadMode.pi,
      );
      expect(resolveAgentLoadMode(envMode: 'omp'), AgentLoadMode.omp);
      expect(resolveAgentLoadMode(configMode: 'omp'), AgentLoadMode.omp);
    });

    test('empty env label falls through to config (no intent)', () {
      expect(
        resolveAgentLoadMode(envMode: '', configMode: 'omp'),
        AgentLoadMode.omp,
      );
    });

    test('unknown env label throws naming FA_AGENT_MODE', () {
      expect(
        () => resolveAgentLoadMode(envMode: 'ompp'),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.toString(),
            'message',
            contains('FA_AGENT_MODE'),
          ),
        ),
      );
    });

    test('unknown config label throws naming agent.mode', () {
      expect(
        () => resolveAgentLoadMode(configMode: 'pii'),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.toString(),
            'message',
            contains('agent.mode'),
          ),
        ),
      );
    });
  });

  group('default partition (GOAL #2416 UT-1)', () {
    test('default essentials retain session_search and working_set', () {
      // GOAL #28 review round 2: session_search rides the keep set
      // always-on (the prompt-recall contract pins it under BOTH engines)
      // — thirteen names plus the harness-owned working_set tool.
      expect(essentialToolNamesByLoadMode[AgentLoadMode.defaultMode], {
        'read',
        'write',
        'edit',
        'ls',
        'bash',
        'bash_job',
        'lsp',
        'web_search',
        'web_fetch',
        'memory_add',
        'memory_search',
        'reply',
        'session_search',
        'working_set',
      });
    });

    test('pi keeps its four tools; omp keeps working_set always available', () {
      expect(essentialToolIdsByLoadMode[AgentLoadMode.pi], {
        'read',
        'write',
        'edit',
        'bash',
      });
      expect(essentialToolIdsByLoadMode[AgentLoadMode.omp], {
        'read',
        'write',
        'edit',
        'bash',
        'ls',
        'task',
        'ask',
        'working_set',
      });
      expect(essentialToolIdsByLoadMode[AgentLoadMode.defaultMode], isNull);
    });

    test('discovery on for default and omp, off for pi', () {
      expect(discoveryEnabledByLoadMode[AgentLoadMode.defaultMode], isTrue);
      expect(discoveryEnabledByLoadMode[AgentLoadMode.omp], isTrue);
      expect(discoveryEnabledByLoadMode[AgentLoadMode.pi], isFalse);
    });

    test('the conditional set names the four capability-bound tools '
        'plus transcribe_audio', () {
      expect(conditionalCapabilityToolNames, {
        'inspect_image',
        'generate_image',
        'generate_video',
        'decide',
        'transcribe_audio',
        // media docs ride the same capability partition (llms.txt tool).
        'model_docs',
        // gh-2639 AC1: the outlook family rides the schema wherever the
        // host wires it (the Outlook add-in host) — capability-conditional,
        // never deferred to the `others` discovery surface, and absent
        // (unregistered) wherever the capability is missing.
        'outlook.read_current_item',
        'outlook.read_attachment',
        'outlook.insert_draft_body',
      });
    });

    test('a wired outlook family stays in the manifest under the default '
        'partition (gh-2639 AC1)', () {
      final wired = resolveToolAvailability(
        capabilities: {'outlook': const ToolCapability.available()},
        scopes: const [],
        essentialNames: essentialToolNamesByLoadMode[AgentLoadMode.defaultMode],
        conditionalNames: conditionalCapabilityToolNames,
      );
      expect(wired.byId['outlook']!.enabled, isTrue);
      expect(
        wired.discoverableNames,
        isNot(contains('outlook.read_current_item')),
      );
      expect(
        wired.discoverableNames,
        isNot(contains('outlook.read_attachment')),
      );
      expect(
        wired.discoverableNames,
        isNot(contains('outlook.insert_draft_body')),
      );
    });
  });

  group('availability demotion (issue #680)', () {
    ToolAvailabilityResolution resolve(
      Set<String> essential, {
      Map<String, bool> tools = const {},
    }) {
      return resolveToolAvailability(
        capabilities: {
          for (final id in knownToolIds) id: const ToolCapability.available(),
        },
        scopes: [(ToolScope.session, ToolsConfig(tools: tools))],
        essentialToolIds: essential,
      );
    }

    test('enabled non-essential ids become discoverable', () {
      final resolution = resolve(
        essentialToolIdsByLoadMode[AgentLoadMode.omp]!,
      );
      expect(resolution.discoverableIds, containsAll(['lsp', 'web_search']));
      expect(
        resolution.discoverableIds,
        everyElement(
          isNot(anyOf(essentialToolIdsByLoadMode[AgentLoadMode.omp]!)),
        ),
      );
    });

    test('essentials are pinned: no scope mention can demote them', () {
      final essential = essentialToolIdsByLoadMode[AgentLoadMode.omp]!;
      // A scope that turns everything off cannot demote an essential to
      // discoverable — but the explicit off still disables it (below).
      final resolution = resolve(essential, tools: {'read': false});
      expect(resolution.discoverableIds, isNot(contains('read')));
      expect(resolution.byId['read']?.enabled, isFalse);
    });

    test('explicit scope on is a standing mount, not discoverable', () {
      final resolution = resolve(
        essentialToolIdsByLoadMode[AgentLoadMode.omp]!,
        tools: {'lsp': true},
      );
      expect(resolution.byId['lsp']?.enabled, isTrue);
      expect(resolution.discoverableIds, isNot(contains('lsp')));
    });

    test('no preset (null essential set) demotes nothing — REG', () {
      final resolution = resolveToolAvailability(
        capabilities: {
          for (final id in knownToolIds) id: const ToolCapability.available(),
        },
        scopes: const [(ToolScope.session, ToolsConfig())],
      );
      expect(resolution.discoverableIds, isEmpty);
    });
  });

  group('MCP family demotion (issue #680 review)', () {
    ToolAvailabilityResolution resolve(
      Set<String> essential, {
      Map<String, bool> tools = const {},
      Iterable<String> servers = const ['ctx', 'db'],
    }) {
      return resolveToolAvailability(
        capabilities: {
          for (final id in knownToolIds) id: const ToolCapability.available(),
        },
        scopes: [(ToolScope.session, ToolsConfig(tools: tools))],
        essentialToolIds: essential,
        mcpServerIds: servers,
      );
    }

    test('enabled families become discoverable — mcp__* is in the card', () {
      final resolution = resolve(
        essentialToolIdsByLoadMode[AgentLoadMode.omp]!,
      );
      expect(resolution.discoverableIds, containsAll(['mcp:ctx', 'mcp:db']));
    });

    test('no preset (null essential set) demotes no family — REG', () {
      final resolution = resolveToolAvailability(
        capabilities: {
          for (final id in knownToolIds) id: const ToolCapability.available(),
        },
        scopes: const [(ToolScope.session, ToolsConfig())],
        mcpServerIds: const ['ctx'],
      );
      expect(resolution.discoverableIds, isNot(contains('mcp:ctx')));
    });

    test('an explicit per-server on is a standing mount', () {
      final resolution = resolve(
        essentialToolIdsByLoadMode[AgentLoadMode.omp]!,
        tools: {'mcp:ctx': true},
      );
      expect(resolution.discoverableIds, isNot(contains('mcp:ctx')));
      expect(resolution.discoverableIds, contains('mcp:db'));
    });

    test('an explicit aggregate mcp on exempts every family', () {
      final resolution = resolve(
        essentialToolIdsByLoadMode[AgentLoadMode.omp]!,
        tools: {'mcp': true},
      );
      expect(
        resolution.discoverableIds.where((id) => id.startsWith('mcp:')),
        isEmpty,
      );
    });

    test('a disabled family is not discoverable — off stays off', () {
      final resolution = resolve(
        essentialToolIdsByLoadMode[AgentLoadMode.omp]!,
        tools: {'mcp:ctx': false},
      );
      expect(resolution.discoverableIds, isNot(contains('mcp:ctx')));
      expect(resolution.discoverableIds, contains('mcp:db'));
    });

    test('the mcp:false kill-switch disables every family', () {
      final resolution = resolve(
        essentialToolIdsByLoadMode[AgentLoadMode.omp]!,
        tools: {'mcp': false, 'mcp:ctx': true},
      );
      expect(
        resolution.discoverableIds.where((id) => id.startsWith('mcp:')),
        isEmpty,
      );
      expect(
        resolution.mcpServers['ctx'],
        isFalse,
        reason: 'the kill-switch forces the declared value off',
      );
    });
  });
}
