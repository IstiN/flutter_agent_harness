// Prompt composition for the terminal CLI core (a facade library importing
// `agent_cli.dart`; extracted under the issue #679 line cap): the system-prompt assembly
// from the active mode's base prompt (or the explicit override) plus the
// project-context and skills sections (pi/kimi-style: appended after the
// base prompt). Per-instance fields stay on [AgentCli] — extensions
// cannot add fields.
library;

import 'dart:async';
import 'package:meta/meta.dart';
import '../skills/skills.dart';
import '../prompts/prompts.g.dart'
    show
        cliMessagingSectionPrompt,
        cliPiModePrompt,
        finalizeGateContractPrompt,
        recallHygienePrompt,
        workingSetPrompt,
        contextHygienePrompt,
        pinnedSteeringPrompt;
import '../prompts/project_context.dart';
import '../prompts/shell_facts.dart' show shellFactsPromptSection;
import '../compaction/compaction.dart';
import 'cli_config.dart';
import '../memory_config.dart';

import 'agent_cli.dart';

extension AgentCliPromptComposition on AgentCli {
  /// Whether the pi benchmark mode is active for this session (issue
  /// #679): the executable resolves flag > env > config (AC3) and passes
  /// the result via [AgentCliConfig.agentMode].
  /// Internal: shared across the agent_cli facade files.
  @internal
  bool get piActive => config.agentMode == 'pi';

  /// Rebuilds the agent's system prompt from the active mode (or the
  /// explicit override) plus the project-context and skills sections
  /// (pi/kimi-style: appended after the base prompt).
  /// Internal: shared across the agent_cli facade files.
  @internal
  void applyPromptComposition() {
    if (piActive) {
      // pi mode (issue #679): the bare benchmark profile — the generated
      // `mode_pi` template (identity, 4 tool docs, safety rules) plus the
      // project-context section (AGENTS.md — pi loads it, parity). NO
      // skills, memory, messaging, MCP, or ext sections. Late-arriving
      // MCP tool docs are stripped by the pi override in
      // refilterMcpTools, so recomposing here stays bare.
      agent.state.systemPrompt = mcp.composePrompt(
        _withFinalizeGate(cliPiModePrompt),
        contextSection: formatProjectContext(context),
        skillsSection: '',
      );
      return;
    }
    agent.state.systemPrompt = mcp.composePrompt(
      _withFinalizeGate(
        config.systemPrompt ??
            _withContextIncludes(
              _withRecallContract(currentMode.systemPrompt),
            ),
      ),
      contextSection: formatProjectContext(context),
      // gh-2691: spawn-time shell facts ride beside the project context.
      shellSection: shellFactsSection,
      skillsSection: formatSkillsForPrompt(
        cliEnabledSkills,
        touchedPaths: touchedPaths,
        cwd: env.cwd,
        // gh-1440 freshness disclosure: the stamp is the LAST SCAN's
        // wall-clock (not "now"), so an unchanged fingerprint renders a
        // byte-identical section (AC1); genuinely new entries carry the
        // mid-session flag; the knob-off mode swaps the stamp for the
        // staleness footer (AC7).
        scannedAt: skillsScannedAt,
        midSessionNames: midSessionSkillNames,
        liveRediscovery: config.skillsLiveRediscovery,
      ),
      memorySection: memorySection,
      messagingSection: _messagingSection(),
      extSection: ext.promptSection,
    );
  }

  /// The FinalizeGate contract (gh-1412, gh-1516): unattended sessions
  /// run with the verify-produced-state-before-declaring-done contract
  /// appended to the base prompt. Keyed on ATTENDANCE — the boot's
  /// `headlessRun` (`fa -p`, the bench), never on the approval mode: an
  /// interactive TUI in autopilot is attended and stays contract-free;
  /// an interactive `/approval` switch never recomposes the contract
  /// (v1: no interactive-mode behavior change).
  String _withFinalizeGate(String base) =>
      config.headlessRun ? '$base\n\n$finalizeGateContractPrompt' : base;

  /// The context includes (issue #2423 C1/C7): the working-set contract
  /// and the context-hygiene rules ride the MODE prompt on every host —
  /// `working_set` has no availability id, so it is registered in every
  /// load mode and the paragraph never names an absent tool. gh-2492 C7:
  /// the pinned-steering contract rides beside them. NOT composed over an
  /// explicit `systemPrompt` override (same rule as the recall contract:
  /// an override IS the whole prompt, byte-exact).
  String _withContextIncludes(String base) =>
      '$base\n\n$workingSetPrompt\n\n$contextHygienePrompt'
      '\n\n$pinnedSteeringPrompt';

  /// The recall-hygiene contract (issue #1380 A3): structured-engine
  /// sessions run with the total-recall contract appended to the MODE
  /// prompt — reference = search, the resume ritual over the obligations
  /// ledger, commit in the open, the durable-vs-session boundary, the dig
  /// idioms. Present iff the boot-resolved engine is structured (AC6 —
  /// the same expression the compaction driver and the ledger ingest
  /// gate on); a classic session's prompt stays byte-identical (E3).
  /// NOT composed in pi mode (the benchmark profile strips the compaction
  /// tools the contract names — a prompt referencing absent tools lies)
  /// and NOT composed over an explicit `systemPrompt` override (an
  /// override IS the whole prompt, byte-exact — the prompt_overrides
  /// suite pins that equality; the caller applies this only to the mode
  /// prompt).
  String _withRecallContract(String base) =>
      effectiveCompactionEngine() != CompactionEngine.structured
      ? base
      : '$base\n\n$recallHygienePrompt';

  /// The `## Agent messaging` prompt section: the agent's own mailbox in
  /// the fabric + how discovery/addressing work. Empty until the session
  /// (and thus the mailbox prefix) exists.
  String _messagingSection() {
    final prefix = subagentManager.mailboxPrefix;
    if (subagentManager.messaging == null || prefix.isEmpty) return '';
    return cliMessagingSectionPrompt.replaceAll(
      '{{mailbox}}',
      subagentManager.mailboxOf(subagentManager.selfId),
    );
  }

  /// The runtime `memory:` section (project `.fah/config.yaml` wins over
  /// the user-level one — the same merge as boot). Re-read on every
  /// memory operation by the controller's configSource; a broken file
  /// keeps the last good config (the controller swallows source errors).
  MemoryConfig? liveMemoryConfig() {
    final project = loadProjectMemoryConfig(env.cwd);
    if (project != null) return project;
    final home = config.homeDir;
    return home == null ? null : loadCliConfig(home).memory;
  }

  /// Re-reads the `<memory>` section from the memory stores and recomposes
  /// the prompt when it changed.
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> refreshMemorySection() async {
    final section = await memory.formatPromptSection();
    if (section == memorySection) return;
    memorySection = section;
    applyPromptComposition();
  }

  /// Probes the env's shell flavor once and installs the spawn-time
  /// shell-facts section (gh-2691): which interpreter executes the `bash`
  /// tool on this host and its syntax contract, known BEFORE the first
  /// command. The capability rides the env itself ([ShellFlavorReporting]
  /// — LocalExecutionEnv reports, decorators forward, web/memory envs
  /// never implement it and render nothing), so no dart:io crosses here.
  /// `unknown` renders an honest empty section. Called at boot after the
  /// first composition (loadAgentContext) — the probe is one memoized
  /// spawn; recompose only when the section is new.
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> refreshShellFactsSection() async {
    String section = '';
    try {
      // `env` is a CwdOverrideEnv: its ForwardingShellFlavorReporting mixin
      // forwards to the delegate when the delegate reports, `unknown`
      // otherwise — wrapping never fakes the capability (gh-2497), so an
      // unknown renders the honest empty section here.
      section = shellFactsPromptSection(await env.shellFlavor());
    } on Object {
      section = '';
    }
    if (section == shellFactsSection) return;
    shellFactsSection = section;
    applyPromptComposition();
  }
}
