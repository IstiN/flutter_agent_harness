/// Skill invocation and management commands split from [AgentCli] to keep
/// agent_cli.dart under the repo's 2800-line file-size gate. A facade
/// library importing `agent_cli.dart`, so the extension reaches the
/// class's public/@internal surface with no other change.
library;

import 'dart:async';
import 'package:meta/meta.dart';
import 'package:yaml/yaml.dart';
import 'slash_args.dart';
import '../agent/agent_loop.dart';
import '../agent/agent_tool.dart';
import '../task/task.dart';
import '../task/agent_discovery.dart';
import '../skills/builtin_skills.dart';
import '../skills/skill_availability.dart';
import '../skills/skills.dart';
import '../skills/skills_freshness.dart';
import '../skills/skill_renderer.dart';
import '../context.dart';
import '../env/execution_env.dart';
import '../exceptions.dart';
import 'provider_flow.dart';
import '../types.dart';

import 'agent_cli.dart';

typedef MapStringPair = (Map<String, bool>?, String?);
typedef SkillSkillPair = (Skill?, Skill?);
typedef StringStringPair = (String, String);
typedef NameEnableScope = ({String name, bool enable, String scope});
typedef _MergeSeed = ({SkillsConfig config, YamlMap? section, String? error});

/// Implementation members of [AgentCli] for skills: third-party access
/// gating (the startup consent dialog and `/skills access`), `/skill:<name>`
/// invocation (rendering, per-turn tool grants, `context: fork`), and the
/// `/skills` management command.
extension AgentCliSkillsExt on AgentCli {
  /// Which skill/agent sources discovery may scan: everything once the user
  /// granted access, own roots (`.fah`, `.agents`) only otherwise.
  @internal
  Set<SkillSource>? get skillsAllowedSources =>
      skillsAccess == SkillsAccess.granted
      ? null
      : const {SkillSource.fah, SkillSource.agents};

  /// Whether any third-party skill or agent root exists on disk. Only
  /// checked while access is not granted (drives the consent dialog and the
  /// "disabled" hint); listing a directory is metadata, not skill content.
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<bool> detectThirdPartySkillDirs() async {
    if (skillsAccess == SkillsAccess.granted) return false;
    final skillRoots = defaultSkillRoots(cwd: env.cwd, homeDir: config.homeDir);
    final agentRoots = defaultAgentRoots(cwd: env.cwd, homeDir: config.homeDir);
    for (final root in [...skillRoots.projectRoots, ...skillRoots.userRoots]) {
      if (!root.isThirdParty) continue;
      if ((await env.listDir(root.path)).valueOrNull != null) return true;
    }
    for (final root in [...agentRoots.projectRoots, ...agentRoots.userRoots]) {
      if (!skillSourceIsThirdParty(root.source)) continue;
      if ((await env.listDir(root.path)).valueOrNull != null) return true;
    }
    return false;
  }

  /// Prints why third-party skills are missing, when the consent dialog
  /// cannot or will not appear: non-interactive runs, and interactive runs
  /// whose access is already denied. In line mode this prints right after
  /// discovery; in TUI mode `runTuiRepl` re-prints it after the banner —
  /// the alternate screen would wipe the original line.
  void printThirdPartySkillsDisabledHint() {
    if (!thirdPartySkillDirsPresent) return;
    if (skillsAccess == SkillsAccess.granted) return;
    if (io.isInteractive && skillsAccess == SkillsAccess.ask) return;
    io.writeln(
      style.dim(
        'Claude/Copilot/Codex skills or agents found but disabled — '
        '/skills access granted to enable',
      ),
    );
  }

  /// Re-runs skill discovery with the current access gate and recomposes the
  /// system prompt (`/skills reload`, consent changes, `/skills import`,
  /// freshness rescans — gh-1440).
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> reloadSkills() async {
    final roots = defaultSkillRoots(cwd: env.cwd, homeDir: config.homeDir);
    skills = await discoverSkills(
      env,
      projectRoots: roots.projectRoots,
      userRoots: roots.userRoots,
      allowedSources: skillsAllowedSources,
      builtins: builtinSkills(),
      onWarning: (path, message) {
        if (warnedMalformedSkillPaths.contains(path)) return;
        warnedMalformedSkillPaths = {...warnedMalformedSkillPaths, path};
        io.writeln(style.dim(message));
      },
    );
    await _resolveSkillAvailability();
    await _noteSkillScan();
    applyPromptComposition();
  }

  /// Bookkeeping after every discovery scan (boot, `/skills reload`,
  /// consent change, import, freshness rescan) — metadata only, no content
  /// reads: the fingerprint baseline, the prompt stamp timestamp, the boot
  /// name set (frozen at the first scan — the `added mid-session`
  /// baseline), the last-scan name set (the dropped-from-disk baseline),
  /// and the one-line note for skills that vanished since the previous
  /// scan (E-4).
  Future<void> _noteSkillScan() async {
    final names = {for (final s in skills) s.name.toLowerCase()};
    final dropped = lastScanSkillNames.difference(names).toList()..sort();
    if (skillsScannedAt != null && dropped.isNotEmpty) {
      io.writeln(
        style.dim(
          'skills: no longer on disk — dropped from the index: '
          '${dropped.join(', ')}',
        ),
      );
    }
    lastScanSkillNames = names;
    bootSkillNames ??= names;
    skillsScannedAt = DateTime.now();
    skillRootsFingerprint = await _computeSkillRootsFingerprint();
  }

  /// The fingerprint of the consent-filtered default skill roots — the
  /// exact root list discovery scans, so the check can only fire when the
  /// scan's own input changed (I3: third-party roots stay unstat'ed while
  /// consent is denied).
  Future<SkillRootsFingerprint> _computeSkillRootsFingerprint() {
    final roots = defaultSkillRoots(cwd: env.cwd, homeDir: config.homeDir);
    return computeSkillRootsFingerprint(
      env,
      [
        ...roots.projectRoots,
        ...roots.userRoots,
      ].where(_skillRootAllowed).toList(),
    );
  }

  bool _skillRootAllowed(SkillRoot root) =>
      skillsAllowedSources?.contains(root.source) ?? true;

  /// Lowercase names discovered after the boot scan — the `added
  /// mid-session` flag set the prompt skills section renders (sticky for
  /// the session, gh-1440 OQ2).
  /// Internal: shared across the agent_cli facade files.
  @internal
  Set<String> get midSessionSkillNames {
    final boot = bootSkillNames;
    if (boot == null) return const {};
    return lastScanSkillNames.difference(boot);
  }

  /// The per-composition freshness check (gh-1440): stat the allowed skill
  /// roots (one `listDir` per root, zero content reads) and, when the
  /// fingerprint changed since the last scan, rescan through
  /// [reloadSkills] exactly once. `skills.liveRediscovery: false` skips
  /// the check entirely (the prompt's staleness footer discloses the
  /// boot-snapshot semantics; AC7). Any failure keeps the last good
  /// snapshot, warns once, and never blocks composition or the turn (I2).
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> checkSkillsFreshness() async {
    if (!config.skillsLiveRediscovery) return;
    if (rescanning) return; // I5: at most one rescan, even re-entrant
    try {
      final fingerprint = await _computeSkillRootsFingerprint();
      final baseline = skillRootsFingerprint;
      if (baseline == null || fingerprint == baseline) return;
      // The baseline updates only on SUCCESS (the `_noteSkillScan`
      // recompute inside `reloadSkills`): a failed rescan keeps the old
      // baseline, so the next turn retries instead of the check going
      // blind to the stale index (I2).
      rescanning = true;
      try {
        await reloadSkills();
      } finally {
        rescanning = false;
      }
    } on Object catch (error) {
      if (skillsFreshnessWarned) return;
      skillsFreshnessWarned = true;
      io.writeln(
        style.dim(
          'skills: freshness check failed ($error) — keeping the last '
          'good index',
        ),
      );
    }
  }

  /// Resolves the `skills:` toggle scopes (issue #1151 — global
  /// [AgentCliConfig.skillToggles] < project `.fah/config.yaml`) against
  /// [skills], warns about unknown toggle ids once per distinct name,
  /// and recomputes [cliEnabledSkills] + [skillResolution]. A broken
  /// project section is data, not an exception: the error prints and the
  /// last good project toggles stay in effect (the tools twin,
  /// `readToolsScopeFile`, works the same way).
  Future<void> _resolveSkillAvailability() async {
    if (!globalSkillTogglesLoaded) {
      globalSkillTogglesSlot = Map.of(config.skillToggles);
      globalSkillTogglesLoaded = true;
    }
    final project = await _readProjectSkillToggles();
    final resolution = resolveSkillAvailability(
      skills: skills,
      scopes: [
        (SkillToggleScope.global, SkillsConfig(skills: globalSkillTogglesSlot)),
        if (project != null)
          (SkillToggleScope.project, SkillsConfig(skills: project)),
      ],
    );
    final fresh = resolution.unknownIds.difference(warnedSkillToggleIds);
    for (final id in fresh) {
      io.writeln(
        style.dim(
          'skills: toggle "$id" ignored — no discovered skill has that name',
        ),
      );
    }
    if (fresh.isNotEmpty) {
      warnedSkillToggleIds = {...warnedSkillToggleIds, ...fresh};
    }
    skillResolution = resolution;
    cliEnabledSkills = enabledSkills(skills, resolution);
    // gh-1409: republish the operative-pin source set (derived state, P2) —
    // every recompute of the enabled list publishes it, so boot, reload,
    // consent/import and the /skills on|off toggle all keep the agent's
    // pin registry source in lockstep.
    agent.operativeSkills = List.of(cliEnabledSkills);
  }

  /// Re-runs agent-type discovery with the current access gate.
  Future<void> _reloadAgents() => discoverAgentsFromRoots(
    defaultAgentRoots(cwd: env.cwd, homeDir: config.homeDir),
    allowedSources: skillsAllowedSources,
  );

  /// The project `skills:` toggles, read through the [ExecutionEnv] —
  /// scopes travel with the env, mirroring the tools wiring (web-safe,
  /// and visible to the MemoryExecutionEnv test harness). Null when the
  /// file or the section is absent; a present-but-invalid section is
  /// reported and the LAST GOOD toggles stay in effect — one broken
  /// project file must never kill `/skills`, the REPL loop, or boot
  /// (issue #1151 review; the tools twin is `readToolsScopeFile`).
  Future<Map<String, bool>?> _readProjectSkillToggles() async {
    final (read, error) = await _readProjectSkillTogglesFile();
    if (error != null) {
      io.writeln('skills: $error — project scope ignored, keeping last good');
      return lastGoodProjectSkillToggles;
    }
    if (read != null) lastGoodProjectSkillToggles = read;
    return read;
  }

  /// The strict parse behind [_readProjectSkillToggles]: returns
  /// `(null, null)` when the file or the section is absent, `(null,
  /// message)` when the file/section is broken, else the parsed toggles.
  Future<MapStringPair> _readProjectSkillTogglesFile() async {
    final path = '${env.cwd}/.fah/config.yaml';
    final source = (await env.readTextFile(path)).valueOrNull;
    if (source == null || source.trim().isEmpty) return (null, null);
    final Object? doc;
    try {
      doc = loadYaml(source);
    } on Object catch (error) {
      return (null, 'cannot parse $path: $error');
    }
    if (doc is! YamlMap) return (null, 'cannot parse $path: not a yaml map');
    final node = doc['skills'];
    if (node == null) return (null, null);
    try {
      return (SkillsConfig.fromYaml(node).skills, null);
    } on ConfigException catch (error) {
      return (null, 'invalid skills section in $path: ${error.message}');
    }
  }

  /// Changes the third-party consent, persists it through the host callback,
  /// and re-discovers skills and agents under the new gate.
  Future<void> _setSkillsAccess(SkillsAccess access) async {
    skillsAccess = access;
    config.onSkillsAccessChanged?.call(access);
    await reloadSkills();
    await _reloadAgents();
    io.writeln(
      'skills access: ${skillsAccessLabel(access)} — '
      '${skills.length} skill(s) visible',
    );
  }

  /// The consent options of the startup skills dialog.
  static const _skillsAccessOptions = <FlowOption>[
    (
      'granted',
      'Allow',
      'Fa reads .claude, .github and .codex skill/agent dirs (remembered)',
    ),
    ('ask', 'Not now', 'Keep them disabled; ask again next launch'),
    ('denied', 'Never', "Never read other tools' directories (remembered)"),
  ];

  static const _skillsAccessQuestion =
      'Found Claude/Copilot/Codex skills or agents in this project.';

  /// The one-time consent question for third-party skill/agent roots, asked
  /// at REPL start when the config has no decision yet and such roots exist.
  /// "Not now" (or Esc) keeps the undecided state so the next launch asks
  /// again; Allow/Never are persisted by the host.
  ///
  /// Line mode reads answers straight from [lineIterator] (the dispatch loop
  /// has not started yet, so the guided-flow `promptLine` routing cannot
  /// work here); the TUI uses the regular wizard picker.
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> maybePromptSkillsAccess({
    StreamIterator<String>? lineIterator,
  }) async {
    if (skillsAccess != SkillsAccess.ask) return;
    if (!io.isInteractive || !thirdPartySkillDirsPresent) return;
    String? choice;
    if (useTui && tuiController != null) {
      choice = await pickOption(_skillsAccessQuestion, _skillsAccessOptions);
    } else if (lineIterator != null) {
      choice = await _promptSkillsAccessLine(lineIterator);
    } else {
      return;
    }
    if (choice == null || choice == 'ask') {
      io.writeln(
        style.dim(
          'third-party skills stay disabled — change anytime via '
          '/skills access',
        ),
      );
      return;
    }
    await _setSkillsAccess(
      choice == 'granted' ? SkillsAccess.granted : SkillsAccess.denied,
    );
  }

  /// The line-mode branch of [maybePromptSkillsAccess]: numbered options
  /// read directly from [lines] (same pattern as the `/` line-mode menu).
  /// EOF resolves to "Not now".
  Future<String?> _promptSkillsAccessLine(StreamIterator<String> lines) async {
    printFlowOptions(_skillsAccessQuestion, _skillsAccessOptions, null);
    for (;;) {
      io.write('type a number (1-${_skillsAccessOptions.length}): ');
      if (!await lines.moveNext()) return null;
      final answer = lines.current.trim();
      final number = int.tryParse(answer);
      if (number != null &&
          number >= 1 &&
          number <= _skillsAccessOptions.length) {
        final (choice, _, _) = _skillsAccessOptions[number - 1];
        return choice;
      }
      if (answer.isEmpty) return null;
      io.writeln('invalid selection: $answer');
    }
  }

  /// `/skill:<name> [args]` and the `/<name>` alias: renders the skill body
  /// (argument substitution + shell injections), applies its per-turn tool
  /// grants, then runs it — inline as a user message, or forked into a
  /// subagent when the manifest says `context: fork`.
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> runSkillCommand(String rest) async {
    final (name, args) = _parseSkillInvocation(rest);
    var skill = cliEnabledSkills
        .where((s) => s.name.toLowerCase() == name.toLowerCase())
        .firstOrNull;
    // gh-1440: on a miss, the resolution (toggled-off report, cold-resolve,
    // exact `unknown skill` wording) runs in [_resolveSkillMiss] — it
    // prints why a null came back.
    skill ??= await _resolveSkillMiss(name);
    if (skill == null) return;
    if (!skill.userInvocable) {
      io.writeln('skill ${skill.name} is model-only (user-invocable: false)');
      return;
    }
    io.writeln('skill ${skill.name} — ${skill.filePath}');
    final SkillRenderResult rendered;
    try {
      rendered = await renderSkillBody(
        env,
        skill,
        args: args,
        sessionId: session?.cachedId,
        projectDir: env.cwd,
        shellExecutionEnabled: !config.skillsDisableShellExecution,
      );
    } on SkillRenderException catch (error) {
      io.writeln('skill ${skill.name}: $error');
      return;
    }
    for (final note in rendered.notes) {
      io.writeln(style.dim('  ${skill.name}: $note'));
    }
    // Claude `allowed-tools`/`disallowed-tools` become per-turn approval
    // grants. Only plain tool names grant; `Bash(git:*)` patterns are
    // reported as discovery notes (see SkillManifest.notes).
    approval.clearTurnGrants();
    approval.grantForTurn(
      allow: skill.manifest.plainAllowedTools,
      deny: skill.manifest.disallowedTools,
    );
    if (skill.manifest.contextFork) {
      await _runForkedSkill(skill, rendered.body);
      return;
    }
    if (isBusy) {
      agent.steer(UserMessage.text(rendered.body));
    } else {
      // The grants armed above ARE this run's policy — carry them past the
      // funnel's run-boundary expiry (issue #2268). They expire at the next
      // run boundary: a fork result, job notice, or any other reaction run
      // starts clean.
      startRun(rendered.body, carryTurnGrants: true);
    }
  }

  /// `context: fork` skills run the rendered body as a subagent task instead
  /// of inline context (Claude Code semantics). `background: true` forks
  /// into a background job — its completion arrives through the normal
  /// task-completion steering; otherwise the result starts a fresh turn so
  /// the main agent can summarize it.
  Future<void> _runForkedSkill(Skill skill, String body) async {
    final tool = toolRegistry.lookup(taskToolName);
    if (tool == null) {
      io.writeln(
        'skill ${skill.name}: context: fork requires the task tool '
        '(unavailable)',
      );
      return;
    }
    final agentName = canonicalTaskAgentName(
      skill.manifest.agent ?? defaultTaskAgentName,
    );
    await _executeForkedSkill(skill, tool, agentName, body);
  }

  /// Runs the fork task through [tool] and reports the outcome; a failed
  /// fork prints and returns — the skill run itself is already committed.
  Future<void> _executeForkedSkill(
    Skill skill,
    AgentTool tool,
    String agentName,
    String body,
  ) async {
    try {
      final result = await tool.execute(
        {
          'context':
              'Skill "${skill.name}" (${skill.filePath}) invoked with '
              'context: fork.',
          'tasks': [
            {'name': skill.name, 'agent': agentName, 'task': body},
          ],
          'background': skill.manifest.background,
        },
        null,
        null,
      );
      await _applyForkResult(skill, result);
    } on Object catch (error) {
      io.writeln('skill ${skill.name}: fork failed: $error');
    }
  }

  /// Handles the result of a forked skill: background jobs just print a
  /// notice; foreground jobs start a new run with the subagent's text output.
  Future<void> _applyForkResult(Skill skill, ToolExecutionResult result) async {
    if (skill.manifest.background) {
      io.writeln(
        style.dim(
          '  forked into a background subagent — its completion will '
          'arrive as a message',
        ),
      );
      return;
    }
    final text = [
      for (final block in result.content)
        if (block is TextContent) block.text,
    ].join('\n');
    startRun(
      'The skill "${skill.name}" ran in a forked subagent. '
      'Its result:\n\n$text',
    );
  }

  /// gh-1440: resolves a `/skill:` name that missed the enabled index —
  /// the toggled-off report, the cold-resolve via full re-discovery, or
  /// the exact `unknown skill` wording (AC4). Prints the outcome and
  /// returns the skill only when it should render as if indexed; null
  /// means the caller returns silently (the reason is already on screen).
  Future<Skill?> _resolveSkillMiss(String name) async {
    // Discovered but toggled off: name the way back instead of a bare
    // "unknown skill" (the toggle scopes, issue #1151).
    final disabled = skills
        .where((s) => s.name.toLowerCase() == name.toLowerCase())
        .firstOrNull;
    if (disabled != null) {
      _reportDisabledSkill(disabled);
      return null;
    }
    // gh-1440 cold-resolve: the index is a cache, not truth — re-run the
    // FULL discovery once before answering `unknown skill` (no ad-hoc
    // file-read side door, I4). Works with `skills.liveRediscovery` off
    // too: the manual escape hatch is always available (AC7).
    final (resolved, coldDisabled) = await _coldResolveSkill(name);
    if (resolved != null) return resolved;
    if (coldDisabled != null) {
      _reportDisabledSkill(coldDisabled);
      return null;
    }
    // True negative keeps today's exact wording — no new noise (AC4).
    io.writeln(
      'unknown skill: $name'
      '${skills.isEmpty ? ' (no skills discovered)' : ''}',
    );
    return null;
  }

  /// One wording for the disabled-skill report — the indexed `/skill:`
  /// path and the cold-resolve path must never drift apart (review:
  /// duplicated message with inconsistent word order).
  void _reportDisabledSkill(Skill skill) {
    final scope = skillResolution.byName[skill.name]?.scope?.name;
    io.writeln(
      'skill ${skill.name} is disabled${scope == null ? '' : ' ($scope)'}'
      ' — enable with /skills on ${skill.name}',
    );
  }

  /// gh-1440 cold-resolve, the `/skill:` miss path: re-runs discovery (full
  /// provenance + manifest parse + toggle resolution through
  /// [reloadSkills]) and returns `(enabled, discovered)` post-reload. A
  /// hit prints the dim refresh warning and the caller renders it exactly
  /// as if indexed; a true miss keeps the caller's exact `unknown skill`
  /// wording (AC4).
  Future<SkillSkillPair> _coldResolveSkill(String name) async {
    await reloadSkills();
    final discovered = skills
        .where((s) => s.name.toLowerCase() == name.toLowerCase())
        .firstOrNull;
    final enabled = cliEnabledSkills
        .where((s) => s.name.toLowerCase() == name.toLowerCase())
        .firstOrNull;
    if (enabled != null) {
      io.writeln(
        style.dim(
          'skill ${enabled.name} discovered since startup — index refreshed',
        ),
      );
    }
    return (enabled, discovered);
  }

  /// Splits `/skill:<name> [args]` into the skill name and its args.
  StringStringPair _parseSkillInvocation(String rest) {
    final splitAt = rest.indexOf(RegExp(r'\s'));
    final name = (splitAt < 0 ? rest : rest.substring(0, splitAt)).trim();
    final args = splitAt < 0 ? '' : rest.substring(splitAt).trim();
    return (name, args);
  }

  /// `/skills [reload|access [ask|granted|denied]|import|on|off <name> [global|project]]`.
  ///
  /// Dispatch only — each branch body lives in its own CC≤2 helper so every
  /// piece stays under the CRAP ratchet even where only the line-mode paths
  /// are test-covered.
  @internal
  Future<void> skillsSlash(String rest) async {
    final (:sub, :args) = splitSlashArgs(rest);
    switch (sub) {
      case '':
        await _skillsListOrMenu();
      case 'reload':
        await _skillsReloadSlash();
      case 'access':
        await _skillsAccessEntry(args);
      case 'import':
        await _importThirdPartySkills();
      case 'on' || 'off':
        await _skillsToggleSlash(sub == 'on', args);
      default:
        io.writeln(
          'unknown /skills subcommand: $sub '
          '(try reload, access, import, on, off)',
        );
    }
  }

  /// The bare `/skills` branch: the plain text list (line mode manages via
  /// `/skills access`; a TUI management menu is a follow-up). The freshness
  /// check runs first so the listing is never staler than the disk (the
  /// same stat-cheap check every prompt composition runs).
  Future<void> _skillsListOrMenu() async {
    await checkSkillsFreshness();
    _listSkills();
  }

  /// The `/skills reload` branch: re-scan skills + agent types and report.
  Future<void> _skillsReloadSlash() async {
    await reloadSkills();
    await _reloadAgents();
    io.writeln(
      'reloaded: ${skills.length} skill(s), '
      '${discoveredAgents.length} discovered agent type(s)',
    );
  }

  /// The `/skills access` entry: a bare interactive line-mode invocation
  /// runs DETACHED — the sequential REPL loop awaits each command, so an
  /// awaited line-prompted flow would deadlock on its own answer (guided
  /// provider flows use the same pattern; answers arrive through
  /// `pendingPromptAnswer` from the loop's next reads).
  Future<void> _skillsAccessEntry(List<String> args) async {
    final bareInteractiveLine =
        args.isEmpty && io.isInteractive && !(useTui && tuiController != null);
    if (bareInteractiveLine) {
      unawaited(_openSkillsAccessPicker());
      return;
    }
    await _skillsAccessSlash(args.isEmpty ? '' : args.first);
  }

  /// `/skills access [ask|granted|denied]`: bare opens the interactive
  /// picker; a level label changes the consent directly.
  Future<void> _skillsAccessSlash(String arg) async {
    if (arg.isEmpty) {
      // Headless/piped input cannot answer an interactive picker — print
      // the current consent and the way to change it instead.
      if (!io.isInteractive) {
        io.writeln('skills access: ${skillsAccessLabel(skillsAccess)}');
        io.writeln(
          style.dim('  change with /skills access ask|granted|denied'),
        );
        return;
      }
      await _openSkillsAccessPicker();
      return;
    }
    final normalized = arg.trim().toLowerCase();
    if (normalized != 'ask' &&
        normalized != 'granted' &&
        normalized != 'denied') {
      io.writeln('unknown access level: $arg (ask|granted|denied)');
      return;
    }
    await _setSkillsAccess(skillsAccessFromLabel(normalized));
  }

  /// The bare `/skills access` picker: the three consent levels with the
  /// current one marked, through the shared guided-flow option picker (TUI
  /// picker or a numbered line-mode list).
  Future<void> _openSkillsAccessPicker() async {
    const title = 'Third-party skills access';
    const options = <FlowOption>[
      ('ask', 'Ask', 'Prompt at startup when third-party roots are found'),
      ('granted', 'Granted', 'Read Claude/Copilot/Codex skill and agent dirs'),
      ('denied', 'Disabled', "Never read other tools' directories"),
    ];
    final choice = await pickOption(
      title,
      options,
      initialKey: skillsAccessLabel(skillsAccess),
    );
    if (choice == null) return;
    final access = skillsAccessFromLabel(choice);
    if (access == skillsAccess) return;
    await _setSkillsAccess(access);
  }

  /// `/skills import`: copies the discovered third-party skills into
  /// `.fah/skills/` so they become owned (no consent gate, no format
  /// quirks). Only the SKILL.md file is copied — auxiliary skill files stay
  /// with the original directory.
  Future<void> _importThirdPartySkills() async {
    final thirdParty = skills
        .where((s) => skillSourceIsThirdParty(s.source))
        .toList();
    if (thirdParty.isEmpty) {
      io.writeln(
        'nothing to import (no third-party skills discovered — '
        'see /skills access)',
      );
      return;
    }
    final ownNames = skills
        .where((s) => !skillSourceIsThirdParty(s.source))
        .map((s) => s.name.toLowerCase())
        .toSet();
    var imported = 0;
    for (final skill in thirdParty) {
      if (ownNames.contains(skill.name.toLowerCase())) {
        io.writeln('  skip ${skill.name} — an own skill with that name exists');
        continue;
      }
      final text = (await env.readTextFile(skill.filePath)).valueOrNull;
      if (text == null) {
        io.writeln('  skip ${skill.name} — cannot read ${skill.filePath}');
        continue;
      }
      final target = '${env.cwd}/.fah/skills/${skill.name}/SKILL.md';
      final writeError = (await env.writeFile(target, text)).errorOrNull;
      if (writeError != null) {
        io.writeln('  failed ${skill.name}: ${writeError.message}');
        continue;
      }
      imported++;
      io.writeln('  imported ${skill.name} → $target');
    }
    if (imported > 0) await reloadSkills();
  }

  /// `/skills` — lists the discovered skills (name, description, location,
  /// source and invocation flags).
  ///
  /// The description column runs through [_skillListDetail].
  void _listSkills() {
    if (skills.isEmpty) {
      final extra = skillsAccess == SkillsAccess.granted
          ? ', .claude/skills, .github/skills, .codex/skills'
          : ' — third-party roots disabled, see /skills access';
      io.writeln(
        'no skills discovered (roots: .fah/skills, .agents/skills$extra)',
      );
      return;
    }
    io.writeln('skills:');
    for (final skill in skills) {
      final decision = skillResolution.byName[skill.name];
      // Display text: a builtin's model-facing description runs hundreds
      // of chars and would wrap one row over a screenful at 80 columns -
      // cap it so one skill stays one terminal line (issue #1151; the
      // system-prompt block keeps the full text).
      final detail = _skillListDetail(skill.description);
      final flags = [
        if (!skill.userInvocable) 'model-only',
        if (!skill.modelInvocable) 'user-only',
        if (skill.manifest.contextFork) 'fork',
        if (skill.manifest.paths.isNotEmpty) 'path-gated',
        // gh-1440: discovered after the boot scan — the same flag the
        // prompt skills section carries, so the management view agrees
        // with what the model sees.
        if (midSessionSkillNames.contains(skill.name.toLowerCase()))
          'added mid-session',
        // The toggle state rides the dim tail (`; off (project)`) so the
        // line format stays one line per skill (issue #1151).
        if (decision != null && !decision.enabled)
          'off (${decision.scope?.name ?? 'default'})',
      ];
      io.writeln(
        '  ${skill.name} — $detail  '
        '${style.dim('${skill.filePath} (${skill.scope.name}, ${skill.source.name}'
        '${flags.isEmpty ? '' : '; ${flags.join(', ')}'})')}',
      );
    }
    // A built-in hidden under a same-named project/user/granted skill gets
    // a shadow note: its absence from the invocation surface is a
    // precedence decision, not a bug (issue #1151).
    for (final builtin in builtinSkills()) {
      final winner = skills
          .where((s) => s.name.toLowerCase() == builtin.name.toLowerCase())
          .firstOrNull;
      if (winner == null || winner.source == SkillSource.builtin) continue;
      io.writeln(
        style.dim(
          '  ${builtin.name}: builtin skill shadowed by '
          '${winner.scope.name} skill',
        ),
      );
    }
    // A non-empty own-skills list still explains missing third-party skills
    // and shows the way out.
    if (skillsAccess != SkillsAccess.granted && thirdPartySkillDirsPresent) {
      io.writeln(
        style.dim(
          'Claude/Copilot/Codex skills are disabled — '
          'enable via /skills access granted',
        ),
      );
    }
  }

  /// `/skills on|off <name> [global|project]` — the per-skill toggle arm,
  /// mirroring `/tools enable|disable <id> [scope]` (issue #1151). Defaults
  /// to the project scope; the settings-hub Skills flow routes here.
  Future<void> _skillsToggleSlash(bool enable, List<String> args) async {
    if (args.isEmpty) {
      io.writeln(
        'usage: /skills ${enable ? 'on' : 'off'} <name> [global|project]',
      );
      return;
    }
    await _applySkillToggle(
      enable,
      args.first,
      args.length > 1 ? args[1] : 'project',
    );
  }

  /// Persists the toggle to [scope] (`global|project`), then re-resolves
  /// availability and recomposes the prompt — same-session effect, no
  /// restart. A failed/unwritable target leaves the live state untouched.
  Future<void> _applySkillToggle(bool enable, String name, String scope) async {
    final skill = skills
        .where((s) => s.name.toLowerCase() == name.toLowerCase())
        .firstOrNull;
    if (skill == null) {
      io.writeln('unknown skill: $name (see /skills)');
      return;
    }
    final persisted = switch (scope) {
      'project' => await _mergeSkillsIntoFile(
        '${env.cwd}/.fah/config.yaml',
        skill.name,
        enable,
      ),
      'global' => await _persistGlobalSkillToggle(skill.name, enable),
      _ => null,
    };
    if (persisted == null) {
      io.writeln('unknown scope: $scope (try global, project)');
      return;
    }
    if (!persisted) return;
    await _resolveSkillAvailability();
    applyPromptComposition();
    io.writeln(
      'skills: ${enable ? 'enabled' : 'disabled'} ${skill.name} '
      '(scope: $scope)',
    );
  }

  /// The global scope is host-owned: the CLI updates its live toggles and
  /// the executable persists them through `onSkillTogglesChanged`.
  Future<bool> _persistGlobalSkillToggle(String name, bool enabled) async {
    globalSkillTogglesSlot = {...globalSkillTogglesSlot, name: enabled};
    globalSkillTogglesLoaded = true;
    final hook = config.onSkillTogglesChanged;
    if (hook == null) {
      io.writeln(
        'skills: no persistence hook — global change kept for this session',
      );
      return true;
    }
    await hook();
    return true;
  }

  /// The live global per-skill toggles for the host's persistence; null
  /// before the first availability resolution, in which case the host
  /// keeps the loaded `skills:` section as-is.
  Map<String, bool>? get globalSkillToggles =>
      globalSkillTogglesLoaded ? globalSkillTogglesSlot : null;

  /// Parses the existing project file body for a toggle merge. Pure —
  /// no env — so the error branches are unit-testable as a table.
  _MergeSeed _mergeSeed(String path, String? source) {
    if (source == null || source.trim().isEmpty) {
      return (config: const SkillsConfig.empty(), section: null, error: null);
    }
    final Object? doc;
    try {
      doc = loadYaml(source);
    } on Object catch (error) {
      return (
        config: const SkillsConfig.empty(),
        section: null,
        error: '$error',
      );
    }
    if (doc is! YamlMap) {
      return (
        config: const SkillsConfig.empty(),
        section: null,
        error: '$path is not a map',
      );
    }
    final section = doc['skills'];
    if (section == null) {
      return (config: const SkillsConfig.empty(), section: null, error: null);
    }
    if (section is! YamlMap) {
      return (
        config: const SkillsConfig.empty(),
        section: null,
        error: 'skills must be a map in $path',
      );
    }
    try {
      return (
        config: SkillsConfig.fromYaml(section),
        section: section,
        error: null,
      );
    } on ConfigException catch (error) {
      // A syntactically valid file with an invalid section (e.g. a
      // non-boolean value) is data, not a crash — same contract as
      // the tools twin and the read path (issue #1151 review CQIw).
      return (
        config: const SkillsConfig.empty(),
        section: null,
        error: error.message,
      );
    }
  }

  /// Rebuilds the file body with `name: enabled` merged into the
  /// `skills:` block. [seed] carries the parsed section, [source] the
  /// original bytes (null/blank → a fresh file).
  String _mergedSkillsBody(
    _MergeSeed seed,
    String? source,
    String name,
    bool enabled,
  ) {
    final buffer = StringBuffer('skills:\n');
    final section = seed.section;
    if (section != null) {
      // The section parser only accepts these spellings, so re-emitting
      // the parsed values keeps the file valid.
      if (section['access'] != null) {
        buffer.write('  access: ${section['access']}\n');
      }
      if (section['disableShellExecution'] != null) {
        buffer.write(
          '  disableShellExecution: ${section['disableShellExecution']}\n',
        );
      }
      // gh-1440: the freshness knob rides the same section — a toggle
      // merge must not drop it.
      if (section['liveRediscovery'] != null) {
        buffer.write('  liveRediscovery: ${section['liveRediscovery']}\n');
      }
    }
    buffer.write(
      SkillsConfig(skills: {...seed.config.skills, name: enabled}).toYaml(),
    );
    final body = (source == null || source.trim().isEmpty)
        ? buffer.toString()
        : replaceTopLevelYamlBlock(source, 'skills', buffer.toString());
    return '$body\n';
  }

  /// Merges `name: enabled` into the `skills:` section of the yaml file at
  /// [path] (surgical top-level block rewrite; everything outside the
  /// block survives byte-for-byte). Inside the block the section's
  /// `access:`/`disableShellExecution:` keys are preserved — they are
  /// valid section keys the toggles parser [SkillsConfig] deliberately
  /// skips, and a toYaml-only rebuild would drop them. A file the merge
  /// cannot parse (broken yaml, non-map doc, invalid section) is data,
  /// not a crash: the error prints and nothing is written.
  Future<bool> _mergeSkillsIntoFile(
    String path,
    String name,
    bool enabled,
  ) async {
    final source = (await env.readTextFile(path)).valueOrNull;
    final seed = _mergeSeed(path, source);
    if (seed.error != null) {
      io.writeln('skills: cannot merge project scope — ${seed.error}');
      return false;
    }
    if (await env.writeFile(
          path,
          _mergedSkillsBody(seed, source, name, enabled),
        )
        is Err) {
      io.writeln('skills: could not write $path');
      return false;
    }
    return true;
  }

  /// The settings-hub Skills row and `/settings` summary label: the live
  /// on/off balance.
  @internal
  String skillsStatusLabel() =>
      '${cliEnabledSkills.length} of ${skills.length} skills available';

  String _skillsEntryDetail(Skill skill) {
    final decision = skillResolution.byName[skill.name];
    if (decision == null) return 'on (default)';
    final where = decision.scope?.name ?? 'default';
    return decision.enabled ? 'on ($where)' : 'off ($where)';
  }

  /// The settings-hub Skills flow: pick a skill, flip it, pick the scope
  /// to persist in — loops until cancelled. Mirrors the Tools flow.
  @internal
  Future<void> skillsSettingsFlow() async {
    for (;;) {
      final pick = await _pickSkillToggle();
      if (pick == null) return;
      await _applySkillToggle(pick.enable, pick.name, pick.scope);
    }
  }

  /// One Skills-flow pass: skill → on/off → scope. Null when the user
  /// cancels any step (or picks Done at the skill list).
  Future<NameEnableScope?> _pickSkillToggle() async {
    final name = await _pickSkillName();
    if (name == null) return null;
    final enable = await _pickSkillEnable(name);
    if (enable == null) return null;
    final scope = await _pickSkillScope(name, enable);
    if (scope == null) return null;
    return (name: name, enable: enable, scope: scope);
  }

  /// The skill pick; `Done` and a cancel both resolve to null.
  Future<String?> _pickSkillName() async {
    final name = await pickOption('skills — pick a skill', [
      for (final skill in skills)
        (skill.name, skill.name, _skillsEntryDetail(skill)),
      ('done', 'Done', ''),
    ]);
    return name == 'done' ? null : name;
  }

  /// The Skills flow's enable/disable picker rows.
  static const _skillActionOptions = <FlowOption>[
    ('on', 'Enable', 'offer the skill to the model again'),
    ('off', 'Disable', 'hide it from invocation, completion and prompt'),
  ];

  /// The enable/disable pick for [name]; null on cancel.
  Future<bool?> _pickSkillEnable(String name) async {
    final action = await pickOption('skills — $name', _skillActionOptions);
    return switch (action) {
      'on' => true,
      'off' => false,
      _ => null,
    };
  }

  /// The scope pick for toggling [name], worded by the chosen action.
  Future<String?> _pickSkillScope(String name, bool enable) =>
      pickOption('skills — ${enable ? 'enable' : 'disable'} $name in', [
        ('project', 'Project', '${env.cwd}/.fah/config.yaml'),
        ('global', 'Global', '~/.fah/config.yaml'),
      ]);
}

/// The `/skills` description column: capped so a row's visible part stays
/// inside one ~80-col terminal line - a builtin's model-facing description
/// runs hundreds of chars and wrapped greet off the #927 consent suite's
/// 80x24 screen. The system-prompt block and the TUI completion overlay
/// keep the full text.
String _skillListDetail(String description) {
  const cap = 57;
  if (description.length <= cap) return description;
  return '${description.substring(0, cap)}…';
}
