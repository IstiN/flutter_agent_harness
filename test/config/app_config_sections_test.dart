// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// The app loader's pure section semantics (issue #1078): UT-1 (4-scope
/// tools resolution + load-mode precedence) and UT-3 (malformed/garbage
/// yaml per section → defaults + a warning naming file + section, AC7).
/// E1 (app-UI store wins, yaml fills gaps) is exercised at the merge map
/// level here too — the same precedence the service wires live.
///
/// Pure: `dart test`, no IO, no Flutter.
library;

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

YamlMap _doc(String text) => loadYaml(text) as YamlMap;

const _allPresent = ToolCapability.available();
Map<String, ToolCapability> _caps() => {
  for (final id in knownToolIds) id: _allPresent,
};

void main() {
  group('UT-1 tools scope stack', () {
    test('global < project < runtime: deepest wins per key', () {
      final app = parseAppConfigSections(
        userDoc: _doc('tools:\n  web_search: false\n  read: false\n'),
        projectDoc: _doc('tools:\n  web_search: true\n  write: false\n'),
      );
      final resolution = resolveToolAvailability(
        capabilities: _caps(),
        // The app stacks user (global) + project + the store (runtime).
        scopes: [
          (ToolScope.global, app.userTools),
          (ToolScope.project, app.projectTools),
          (ToolScope.runtime, const ToolsConfig()),
        ],
      );
      expect(resolution.byId['web_search']!.enabled, isTrue);
      expect(resolution.byId['web_search']!.scope, ToolScope.project);
      expect(resolution.byId['read']!.enabled, isFalse);
      expect(resolution.byId['read']!.scope, ToolScope.global);
      expect(resolution.byId['write']!.enabled, isFalse);
      // The capability floor cannot be force-enabled (fix contract 3).
      final floored = resolveToolAvailability(
        capabilities: {
          ..._caps(),
          'web_search': const ToolCapability.absent('not wired'),
        },
        scopes: [
          (
            ToolScope.global,
            parseAppConfigSections(
              userDoc: _doc('tools:\n  web_search: true\n'),
            ).userTools,
          ),
        ],
      );
      expect(floored.byId['web_search']!.enabled, isFalse);
    });

    test('E1: the runtime (app-UI store) scope beats yaml intents', () {
      final app = parseAppConfigSections(
        userDoc: _doc('tools:\n  web_search: false\n'),
      );
      final resolution = resolveToolAvailability(
        capabilities: _caps(),
        scopes: [
          (ToolScope.global, app.userTools),
          // The user re-enabled the tool in the app UI (ToolsAvailabilityStore).
          (ToolScope.runtime, const ToolsConfig(tools: {'web_search': true})),
        ],
      );
      expect(resolution.byId['web_search']!.enabled, isTrue);
      expect(resolution.byId['web_search']!.scope, ToolScope.runtime);
    });

    test('omp load mode demotes the lean schema + registers discovery', () {
      final app = parseAppConfigSections(
        userDoc: _doc('agent:\n  mode: omp\n'),
      );
      expect(app.loadMode, AgentLoadMode.omp);
      final resolution = resolveToolAvailability(
        capabilities: _caps(),
        essentialToolIds: essentialToolIdsByLoadMode[app.loadMode],
        scopes: [(ToolScope.runtime, const ToolsConfig())],
      );
      for (final id in essentialToolIdsByLoadMode[AgentLoadMode.omp]!) {
        expect(resolution.byId[id]!.enabled, isTrue, reason: id);
      }
      expect(resolution.discoverableIds, contains('sqlite'));
      expect(discoveryEnabledByLoadMode[app.loadMode], isTrue);
    });

    test('E4: pi load mode is the exact 4-tool benchmark base', () {
      final app = parseAppConfigSections(userDoc: _doc('agent:\n  mode: pi\n'));
      final resolution = resolveToolAvailability(
        capabilities: _caps(),
        essentialToolIds: essentialToolIdsByLoadMode[app.loadMode],
        scopes: [(ToolScope.runtime, const ToolsConfig())],
      );
      expect(app.loadMode, AgentLoadMode.pi);
      // pi (#679): the 4 essentials stay enabled; every other enabled id is
      // demoted to discoverable, and pi has discovery OFF — so the gate
      // mounts exactly the benchmark base and nothing else.
      final enabled = resolution.byId.entries
          .where((e) => e.value.enabled)
          .map((e) => e.key)
          .toSet();
      final piEssential = essentialToolIdsByLoadMode[AgentLoadMode.pi]!;
      expect(enabled.containsAll(piEssential), isTrue);
      // Everything enabled beyond the base is demoted (and discovery is
      // off in pi, so the gate mounts exactly the benchmark base).
      expect(
        enabled
            .difference(piEssential)
            .every(resolution.discoverableIds.contains),
        isTrue,
      );
      expect(discoveryEnabledByLoadMode[AgentLoadMode.pi], isFalse);
    });

    test('load-mode precedence: FA_AGENT_MODE beats agent.mode', () {
      final app = parseAppConfigSections(
        userDoc: _doc('agent:\n  mode: pi\n'),
        envMode: 'omp',
      );
      expect(app.loadMode, AgentLoadMode.omp);
    });
  });

  group('UT-3 malformed sections (AC7)', () {
    test('garbage roles → default + warning naming file+section', () {
      final app = parseAppConfigSections(
        userDoc: _doc('roles:\n  default: not-a-chain\n'),
      );
      expect(app.roles, isNull);
      expect(app.warnings, hasLength(1));
      expect(app.warnings.single, contains('~/.fah/config.yaml'));
      expect(app.warnings.single, contains('roles'));
    });

    test('garbage tools survives alongside a valid sibling section', () {
      final app = parseAppConfigSections(
        userDoc: _doc(
          'tools: oops\nproviderTimeouts:\n  streamIdleTimeoutMs: 1000\n',
        ),
      );
      expect(app.userTools, isEmpty);
      expect(app.providerTimeouts!.streamIdle, const Duration(seconds: 1));
      expect(app.warnings.single, contains('tools'));
    });

    test('garbage user ttsr degrades to project rules with warnings', () {
      final app = parseAppConfigSections(
        userDoc: _doc('ttsr: 42\n'),
        projectRulesDoc: _doc('rules: [{name: r, pattern: "x", body: b}]'),
      );
      // The user section is dead (warning, AC7); the project rules file
      // still lands — the CLI merge shape (project rules + settings).
      expect(app.ttsr!.settings.enabled, TtsrSettings.defaultSettings.enabled);
      expect(app.ttsr!.rules.single.name, 'r');
      expect(
        app.warnings.any(
          (w) => w.contains('ttsr') && w.contains('~/.fah/config.yaml'),
        ),
        isTrue,
      );
    });

    test('malformed project rules warn and name the file', () {
      final app = parseAppConfigSections(
        // A rule without a name throws in rulesFromYaml → warning (AC7).
        projectRulesDoc: _doc('rules: [{pattern: "x", body: b}]'),
      );
      expect(app.ttsr, isNull);
      expect(app.warnings.single, contains('.fah/rules.yaml'));
      expect(app.warnings.single, contains('ttsr'));
    });

    test('bad agent.mode → default + warning; other sections still land', () {
      final app = parseAppConfigSections(
        userDoc: _doc('agent:\n  mode: bogus\nredact:\n  blockMode: true\n'),
      );
      expect(app.loadMode, AgentLoadMode.defaultMode);
      expect(app.redact!.blockMode, isTrue);
      expect(app.warnings.single, contains('agent.mode'));
    });

    test('bad FA_AGENT_MODE warns and names the environment', () {
      final app = parseAppConfigSections(envMode: 'wat');
      expect(app.loadMode, AgentLoadMode.defaultMode);
      expect(app.warnings.single, contains('FA_AGENT_MODE'));
      expect(app.warnings.single, contains('environment'));
    });

    test('an empty FA_AGENT_MODE is an absent intent, not a warning', () {
      final app = parseAppConfigSections(envMode: '');
      expect(app.loadMode, AgentLoadMode.defaultMode);
      expect(app.warnings, isEmpty);
    });

    test('malformed redact falls back to defaults with a warning', () {
      final app = parseAppConfigSections(userDoc: _doc('redact: [1, 2]\n'));
      expect(app.redact!.enabled, RedactionConfig.fromYaml(null).enabled);
      expect(app.warnings.single, contains('redact'));
      expect(app.warnings.single, contains('~/.fah/config.yaml'));
    });

    test('a redact allowlist entry that is not a valid regex warns', () {
      final app = parseAppConfigSections(
        userDoc: _doc('redact:\n  allowlist: ["([bad"]\n'),
      );
      expect(app.redact, isNull);
      expect(app.warnings.single, contains('redact'));
      expect(app.warnings.single, contains('~/.fah/config.yaml'));
    });

    test('malformed providerTimeouts → default + warning', () {
      final app = parseAppConfigSections(
        userDoc: _doc('providerTimeouts:\n  streamIdleTimeoutMs: nope\n'),
      );
      expect(app.providerTimeouts, isNull);
      expect(app.warnings.single, contains('providerTimeouts'));
    });

    test('a dead mcp: section warns (inventory #2 interim)', () {
      final app = parseAppConfigSections(
        userDoc: _doc('mcp:\n  servers: {}\n'),
      );
      expect(app.mcpConfigured, isTrue);
      expect(app.warnings.single, contains('mcp'));
    });
  });

  group('compaction section (gh-2407 tuning parity, thread 7)', () {
    test('a present section parses through the CLI parser — the three '
        'hand-over knobs ride to the app wiring', () {
      final app = parseAppConfigSections(
        userDoc: _doc(
          'compaction:\n'
          '  softRatio: 0.6\n'
          '  handOver:\n'
          '    maxTokens: 4096\n'
          '    hysteresisTurns: 5\n',
        ),
      );
      final tuning = app.compactionTuning;
      expect(tuning, isNotNull);
      expect(tuning!.softRatio, 0.6);
      expect(tuning.handOverMaxTokens, 4096);
      expect(tuning.handOverHysteresisTurns, 5);
      expect(app.warnings, isEmpty);
    });

    test('an absent section reads as absent (defaults)', () {
      final app = parseAppConfigSections(userDoc: _doc('roles:\n  smol: []\n'));
      expect(app.compactionTuning, isNull);
    });

    test('a non-map section warns and falls back to the defaults (AC7)', () {
      final app = parseAppConfigSections(userDoc: _doc('compaction: 42\n'));
      expect(app.compactionTuning, isNull);
      expect(app.warnings.single, contains('compaction'));
    });

    test('a bad value warns and names the file (AC7)', () {
      final app = parseAppConfigSections(
        userDoc: _doc('compaction:\n  softRatio: not-a-number\n'),
      );
      expect(app.compactionTuning, isNull);
      expect(app.warnings.any((w) => w.contains('compaction')), isTrue);
    });

    test('a retry:-only doc is a silent no-op — CLI parity (round-1)', () {
      final app = parseAppConfigSections(
        userDoc: _doc('retry:\n  retriesPerEntry: 5\n'),
      );
      expect(app.roles, isNull);
      expect(app.warnings, isEmpty);
    });

    test('a non-string agent.mode warns and keeps the default (round-1)', () {
      final app = parseAppConfigSections(userDoc: _doc('agent:\n  mode: 42\n'));
      expect(app.loadMode, AgentLoadMode.defaultMode);
      expect(app.warnings.single, contains('agent.mode'));
      expect(app.warnings.single, contains('~/.fah/config.yaml'));
    });

    test('a non-map agent: node warns (round-1)', () {
      final app = parseAppConfigSections(userDoc: _doc('agent: nope\n'));
      expect(app.loadMode, AgentLoadMode.defaultMode);
      expect(app.warnings.single, contains('agent'));
    });

    test('a non-map top-level doc warns and names the file (round-1)', () {
      final app = parseAppConfigSections(
        userDoc: loadYaml('- just\n- a list\n'),
      );
      expect(app.roles, isNull);
      expect(app.warnings.single, contains('expected a map'));
      expect(app.warnings.single, contains('~/.fah/config.yaml'));
    });
  });

  group('subagents section (gh-1956 kill switch, review round 1)', () {
    test('a present section parses through the CLI parser', () {
      final app = parseAppConfigSections(
        userDoc: _doc(
          'subagents:\n'
          '  heartbeatMinutes: 0\n'
          '  stallMinutes: 45\n'
          '  replyAutoSpill: false\n',
        ),
      );
      expect(app.subagents, isNotNull);
      expect(app.subagents!.heartbeatMinutes, 0);
      expect(app.subagents!.stallMinutes, 45);
      // THE kill switch: false must survive the parse — the app host
      // consults it, exactly like the CLI (the review's config-honesty
      // gap: `subagents.replyAutoSpill: false` silently no-op'd here).
      expect(app.subagents!.replyAutoSpill, isFalse);
      expect(app.warnings, isEmpty);
    });

    test('an absent section reads as absent (defaults)', () {
      final app = parseAppConfigSections(userDoc: _doc('provider: x\n'));
      expect(app.subagents, isNull);
      expect(app.warnings, isEmpty);
    });

    test('a non-map section warns and falls back to defaults (AC7)', () {
      final app = parseAppConfigSections(userDoc: _doc('subagents: 42\n'));
      expect(app.subagents, isNull);
      expect(app.warnings.single, contains('subagents'));
      expect(app.warnings.single, contains('~/.fah/config.yaml'));
    });

    test('an unknown key warns and falls back to defaults (AC7)', () {
      final app = parseAppConfigSections(
        userDoc: _doc('subagents:\n  heartbeats: 5\n'),
      );
      expect(app.subagents, isNull);
      expect(app.warnings.single, contains('subagents'));
    });

    test('a bad value type warns and falls back to defaults (AC7)', () {
      final app = parseAppConfigSections(
        userDoc: _doc('subagents:\n  replyAutoSpill: "yes"\n'),
      );
      expect(app.subagents, isNull);
      expect(app.warnings.single, contains('replyAutoSpill'));
    });
  });

  group('GOAL #2394 compaction tuning (host parity, review round 1)', () {
    test('both scopes parse and merge like the CLI: global < project, '
        'deepest key wins', () {
      final app = parseAppConfigSections(
        userDoc: _doc(
          'compaction:\n'
          '  softRatio: 0.6\n'
          '  handOver:\n'
          '    maxTokens: 4096\n'
          '    hysteresisTurns: 5\n',
        ),
        projectDoc: _doc(
          'compaction:\n'
          '  handOver:\n'
          '    hysteresisTurns: 9\n',
        ),
      );
      expect(app.warnings, isEmpty);
      final tuning = app.compactionTuning!;
      expect(tuning.softRatio, 0.6);
      expect(tuning.handOverMaxTokens, 4096);
      expect(tuning.handOverHysteresisTurns, 9);
    });

    test('a bad value warns, names the scope and keeps the other scope '
        '(AC7)', () {
      final app = parseAppConfigSections(
        userDoc: _doc('compaction:\n  softRatio: 1.5\n'),
        projectDoc: _doc('compaction:\n  handOver:\n    hysteresisTurns: 4\n'),
        userSource: '~/.fah/config.yaml',
      );
      expect(
        app.warnings.where(
          (w) => w.contains('~/.fah/config.yaml compaction section skipped'),
        ),
        hasLength(1),
      );
      expect(app.compactionTuning?.handOverHysteresisTurns, 4);
      expect(app.compactionTuning?.softRatio, isNull);
    });

    test('no section → null (the structured defaults apply)', () {
      expect(parseAppConfigSections().compactionTuning, isNull);
    });
  });

  test('voice.contextWindowCap parses; a bad value warns and is null', () {
    final app = parseAppConfigSections(
      userDoc: _doc('voice:\n  contextWindowCap: 200000\n'),
    );
    expect(app.voiceContextWindowCap, 200000);
    final bad = parseAppConfigSections(
      userDoc: _doc('voice:\n  contextWindowCap: 100\n'),
    );
    expect(bad.voiceContextWindowCap, isNull);
    expect(bad.warnings.join(' '), contains('voice.contextWindowCap'));
  });
}
