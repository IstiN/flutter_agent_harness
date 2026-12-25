/// The config service (issue #29 S3): `check / get / set / paths` over the
/// harness config pair — the user file `~/.fah/config.yaml` and the project
/// `<cwd>/.fah/config.yaml` — on top of the abstract [ExecutionEnv]. No
/// `dart:io`, so the SAME service backs the `config` agent tool on every
/// host (VM, desktop app, browser storage, container) and the
/// `fa config check|path|get|set` CLI wrapper.
///
/// Scope model (the `fa-self-config` skill's precedence rule): the project
/// file is read only for the `memory:`, `cube:`, `tools:` and
/// `spills:` sections and
/// each wins over the user file; every other key lives in the user file
/// only. `set` resolves its scope by default to the project file when one
/// exists in the env cwd, else the user file; an explicit scope always wins.
///
/// Writes are surgical line edits — every unrelated line, including
/// comments, stays byte-identical — and the edited text is parsed back
/// through the REAL section parsers BEFORE it is written, so `set` can never
/// persist a file the next boot would reject. The write itself is one
/// `writeFile` call (the [FileSystem] boundary has no rename; torn-write
/// recovery is the host's last-good-config semantics).
///
/// Purity note: this file deliberately does NOT import `lib/src/cli/
/// cli_config.dart` (it uses `dart:io`). The section validators below call
/// the same pure parser classes the CLI config uses; the two structural
/// validators (`skills:`, `providerTimeouts:`) mirror the private strict
/// parsers in `cli_config.dart` and are pinned to it by unit tests.
library;

import 'dart:convert';

import 'package:yaml/yaml.dart';

import '../a2a/a2a_config.dart';
import '../agent/stuck_tool.dart';
import '../agent/foreground_call_budget.dart';
import '../cli/custom_providers.dart';
import '../cli/tui_status_line.dart' show parseTuiSection;
import '../compaction/compaction_engine.dart';
import '../compaction/tuning.dart';
import '../compaction/tuning_env.dart';
import '../cube/config/cube_settings.dart';
import '../env/execution_env.dart';
import '../exceptions.dart';
import '../messaging/fabric_config.dart';
import '../mcp/mcp_config.dart';
import '../memory_config.dart';
import '../power_config.dart';
import '../prompts/project_context.dart' show ProjectContextConfig;
import '../providers/chatgpt_oauth.dart' show chatGptOAuthCredentialsEnvName;
import '../skills/skill_availability.dart';
import '../model_roles/model_roles.dart';
import '../redact/redaction_types.dart';
import '../session_retention.dart';
import '../spill/spill.dart';
import '../cli/links_config.dart';
import '../cli/output_config.dart';
import '../tools/availability.dart';
import '../tools/load_modes.dart';
import '../task/subagent_heartbeat.dart';
import '../ttsr/ttsr.dart';

typedef StringProviderQueueEntryPair = (String, ProviderQueueEntry);
typedef StringConfigScopePair = (String, ConfigScope);

/// Sections the PROJECT file participates in (each wins over the user file).
const _projectSections = {'memory', 'cube', 'tools', 'compaction', 'spills'};

/// gh-241 follow-up #5b (parity with the app, owner live test): the ONE
/// `agent.*` key the project file participates in — the CLI reads it
/// through `loadProjectContextWindowCap`, exactly like the Flutter app.
/// Every other `agent.*` key stays user-only (still dead config there).
const _projectAgentKeys = {'agent.contextWindowCap'};

/// Whether the project file is READ for [key] (a dotted config key).
bool _projectParticipates(String key) =>
    _projectSections.contains(key.split('.').first) ||
    _projectAgentKeys.contains(key);

/// Every top-level key the runtime config actually reads (the keys
/// `CliConfig.fromYaml` consumes, plus the `roles:` group members). The
/// source-text pin keeping this set honest lives in
/// `test/config/config_service_test.dart`.
const configTopLevelKeys = <String>{
  'provider',
  'model',
  'baseUrl',
  'mode',
  'approvalMode',
  'allowedTools',
  'prompts',
  'roles',
  'modelOverrides',
  'retry',
  'ttsr',
  'memory',
  'cube',
  'tools',
  'redact',
  'spills',
  'sessions',
  'projectContext',
  'compaction',
  'customProviders',
  'models',
  'mcp',
  'a2a',
  'providerTimeouts',
  'agent',
  'voice',
  'images',
  'skills',
  'subagents',
  'fabric',
  'power',
  'tui',
  'links',

  // The main-model provider queue (issue #418): a top-level section in
  // project/user yaml (and the FA_PROVIDERS_QUEUE env) parsed by the
  // queue resolver (lib/src/model_roles/providers_queue.dart).
  'providersQueue',

  // Console-output behavior flags (gh-1198): the opt-in live thinking
  // stream (`output.streamThinking`).
  'output',

  // The self-update policy (issue #1377): the `auto_update` scalar
  // (`true`/`false`/`"notify"`), read by CliConfig.fromYaml and validated
  // by the strict scalar mirror below (this file cannot import
  // cli_config.dart — it uses dart:io).
  'auto_update',
};

/// Top-level keys that carry a plain string value.
const _scalarKeys = {'provider', 'model', 'baseUrl', 'mode', 'approvalMode'};

/// Members of the roles group — parsed together by one
/// `ModelRolesConfig.fromYaml` call over the whole document.
const _rolesGroupKeys = {'roles', 'modelOverrides', 'retry'};

/// The `mcp.servers.<id>` members that require host process spawning —
/// platform-inapplicable on web/iOS container hosts (issue #29 AC11).
const _processBoundMembers = {'command', 'args', 'env'};

/// Write scope of a `set`.
enum ConfigScope { global, project }

/// One config problem (or dead-config note) found by [ConfigService.check].
final class ConfigDiagnostic {
  const ConfigDiagnostic(this.file, this.message);

  /// The file the diagnostic came from.
  final String file;

  /// The named diagnostic (section + reason).
  final String message;

  @override
  String toString() => '$file: $message';
}

/// Result of [ConfigService.check].
final class ConfigCheckReport {
  final errors = <ConfigDiagnostic>[];
  final warnings = <ConfigDiagnostic>[];
  final notes = <String>[];

  /// True when no error was found (warnings do not fail the check — they
  /// mirror the runtime, which silently ignores unknown keys).
  bool get ok => errors.isEmpty;
}

/// Renders a [ConfigCheckReport] as the canonical multi-line text both
/// surfaces print: `fa config check` (exit code 1 on failure) and the
/// `config` agent tool's `check` op — one rendering, never two.
String renderConfigCheckReport(ConfigCheckReport report) {
  return '${[for (final error in report.errors) 'error: $error', for (final warning in report.warnings) 'warning: $warning', for (final note in report.notes) 'note: $note', report.ok ? 'config check: ok' : 'config check: failed'].join('\n')}\n';
}

/// Result of [ConfigService.get].
final class ConfigGetResult {
  const ConfigGetResult({
    required this.key,
    required this.found,
    this.display,
    this.scope,
    this.file,
    this.notApplicable,
  });

  /// The requested dotted key.
  final String key;

  /// Whether an effective value exists (project scope wins per section).
  final bool found;

  /// The effective value rendered (scalars verbatim, maps/lists compact
  /// JSON). Null when [found] is false.
  final String? display;

  /// Which file the value came from: `global` or `project`.
  final String? scope;

  /// The file path the value came from.
  final String? file;

  /// Why the key is not applicable on this host (platform-inapplicable
  /// keys — an MCP stdio server on web/iOS, issue #29 AC11/E13), or null.
  /// Never silently ignored: `get` renders the reason, `set` refuses the
  /// write.
  final String? notApplicable;
}

/// Result of [ConfigService.set].
final class ConfigSetResult {
  const ConfigSetResult({
    required this.key,
    required this.file,
    required this.scope,
    required this.oldDisplay,
    required this.newDisplay,
    required this.application,
  });

  /// The dotted key that was written.
  final String key;

  /// The file that was edited.
  final String file;

  /// `global` or `project`.
  final String scope;

  /// The previous value display, `(absent)` when the key was not set.
  final String oldDisplay;

  /// The value that was written.
  final String newDisplay;

  /// Whether/when the change applies at runtime (live re-read surface or
  /// next boot).
  final String application;
}

/// One config file location reported by [ConfigService.paths].
final class ConfigPathInfo {
  const ConfigPathInfo(this.label, this.path, this.exists);

  /// Human label (`global config`, `project config`, `project rules`, ...).
  final String label;

  /// Absolute path (or a host note in place of the path).
  final String path;

  /// Whether the file exists.
  final bool exists;
}

/// The config service over one [ExecutionEnv]. See the library docs.
final class ConfigService {
  /// Creates the service. [homeDir] may be null on hosts without a home
  /// directory (web) — the global scope answers "not available" instead of
  /// guessing a path. [supportsProcesses] is false on hosts that cannot
  /// spawn host-side processes (web browser, iOS/Android containers): the
  /// stdio-server members of `mcp:` then answer "not applicable on this
  /// host" instead of resolving or writing dead config (issue #29 AC11).
  ConfigService({
    required this.env,
    this.homeDir,
    this.supportsProcesses = true,
    this.environment,
  });

  /// The execution env the service reads and writes through.
  final ExecutionEnv env;

  /// The user home directory, or null when the host has none.
  final String? homeDir;

  /// The host process environment (gh-2582), injected by the host —
  /// null on hosts without one (web). The compaction provenance surfaces
  /// read the `FA_COMPACTION__*` channel and the `FA_PROVIDERS_QUEUE`
  /// queue scope from here; null = the env channel does not exist and
  /// the layers resolve from the files alone (byte-identical legacy).
  final Map<String, String>? environment;

  /// Whether this host can spawn host-side processes (MCP stdio servers).
  final bool supportsProcesses;

  /// The user config file, or null when the host has no home directory.
  String? get globalConfigPath =>
      homeDir == null ? null : '$homeDir/.fah/config.yaml';

  /// The project config file (resolved against the env cwd).
  String get projectConfigPath => '${env.cwd}/.fah/config.yaml';

  /// Validates both config files with the real section parsers. Missing
  /// files are fine (defaults apply); syntax errors, strict-section schema
  /// errors and bad scalar types are errors; unknown top-level keys are
  /// warnings (the runtime silently ignores them — the check does not).
  Future<ConfigCheckReport> check() async {
    final report = ConfigCheckReport();
    _checkCompactionEnvChannel(report);
    final globalPath = globalConfigPath;
    await _checkGlobalScope(globalPath, report);
    final projectPath = projectConfigPath;
    if (globalPath != null &&
        _normalizePath(projectPath) == _normalizePath(globalPath)) {
      // cwd == home resolves the project scope to the user file itself; a
      // second pass would validate the same bytes twice and flag every
      // user-only key as dead config (gh-1573). One file, one pass.
      report.notes.add(
        'project config resolves to the global file — skipped: $projectPath',
      );
      return report;
    }
    final projectText = await _readTextOrNull(projectPath);
    if (projectText == null) {
      report.notes.add('project config absent (defaults apply): $projectPath');
    } else {
      _checkProjectScope(projectText, projectPath, report);
    }
    return report;
  }

  /// The `FA_COMPACTION__*` env channel (gh-2582): strict values — a bad
  /// value or an unknown variable is an ERROR naming the env var (the
  /// boot refuses the same way), and every recognized, set variable is
  /// LISTED as a note naming the knob it overrides (AC3).
  void _checkCompactionEnvChannel(ConfigCheckReport report) {
    final env = environment;
    if (env == null) return;
    try {
      parseCompactionEnvOverrides(env);
    } on ConfigException catch (error) {
      report.errors.add(ConfigDiagnostic('environment', error.message));
    }
    for (final line in compactionEnvOverridesReport(env)) {
      final split = line.indexOf('=');
      final name = line.substring(0, split);
      final knob = switch (name) {
        faCompactionSoftRatioEnvVar => 'compaction.softRatio',
        faCompactionTriggerRatioEnvVar => 'compaction.triggerRatio',
        faCompactionReserveTokensEnvVar => 'compaction.reserveTokens',
        faCompactionKeepRecentTokensEnvVar => 'compaction.keepRecentTokens',
        faCompactionHandOverMaxTokensEnvVar => 'compaction.handOver.maxTokens',
        _ => 'compaction.handOver.hysteresisTurns',
      };
      report.notes.add('$knob from env ($name)');
    }
  }

  /// The global scope: absent, or parsed for diagnostics and host
  /// warnings.
  Future<void> _checkGlobalScope(
    String? globalPath,
    ConfigCheckReport report,
  ) async {
    if (globalPath == null) {
      report.notes.add(
        'global scope unavailable on this host (no home directory)',
      );
    } else {
      final text = await _readTextOrNull(globalPath);
      if (text == null) {
        report.notes.add('global config absent (defaults apply): $globalPath');
      } else {
        _collectDiagnostics(text, globalPath, report.errors, report.warnings);
        _collectHostWarnings(_tryParse(text), globalPath, report.warnings);
      }
    }
  }

  /// The project scope: diagnostics (errors join the report, warnings
  /// via a local list), dead-config warnings, host warnings.
  void _checkProjectScope(
    String projectText,
    String projectPath,
    ConfigCheckReport report,
  ) {
    final projectWarnings = <ConfigDiagnostic>[];
    _collectDiagnostics(
      projectText,
      projectPath,
      report.errors,
      projectWarnings,
    );
    report.warnings.addAll(projectWarnings);
    final doc = _tryParse(projectText);
    // Dead config: sections the project file is never read for.
    _warnDeadProjectConfig(doc, projectPath, report.warnings);
    _collectHostWarnings(doc, projectPath, report.warnings);
  }

  /// gh-241 follow-up #5b (B1): a key the CLI does not read from the
  /// project file is dead config — named individually under `agent.*`
  /// (only agent.contextWindowCap is project-scoped).
  void _warnDeadProjectConfig(
    YamlMap? doc,
    String projectPath,
    List<ConfigDiagnostic> warnings,
  ) {
    if (doc == null) return;
    for (final key in doc.keys) {
      final name = '$key';
      // `agent:` participates through `contextWindowCap` alone: name
      // the OTHER agent keys, never the section as a whole.
      final agentNode = name == 'agent' ? doc[key] : null;
      if (agentNode is YamlMap) {
        for (final sub in agentNode.keys) {
          final subKey = 'agent.$sub';
          if (_projectParticipates(subKey)) continue;
          warnings.add(
            ConfigDiagnostic(
              projectPath,
              '"$subKey" in the project file is dead config — of '
              '`agent.*` only agent.contextWindowCap is read from here',
            ),
          );
        }
        continue;
      }
      if (!_projectParticipates(name)) {
        warnings.add(
          ConfigDiagnostic(
            projectPath,
            '"$key" in the project file is dead config — only '
            '${_projectSections.join('/')}/agent.contextWindowCap are '
            'read from here',
          ),
        );
      }
    }
  }

  /// Resolves one dotted [key] (`memory.projectPath`, `tools.web_search`,
  /// `provider`, `mcp.servers.fs.url`, ...) to its effective value. Project
  /// scope wins for the project-capable sections; everything else comes
  /// from the user file. Unknown top-level keys throw — `get` must catch
  /// typos, not report them as "not set".
  Future<ConfigGetResult> get(String key) async {
    final segments = _parseKey(key);
    final top = segments.first;
    if (!configTopLevelKeys.contains(top)) {
      throw ConfigException(
        'unknown config key: "$top" (known top-level keys: '
        '${configTopLevelKeys.join(', ')})',
      );
    }
    final memberRefusal = _stdioServerRefusal(segments);
    if (memberRefusal != null) {
      return ConfigGetResult(
        key: key,
        found: false,
        notApplicable: _mcpStdioNote(memberRefusal),
      );
    }
    // gh-2582 AC3: for the compaction tuning knobs the queue-entry and
    // env channels sit ABOVE the files — resolve them first.
    final queueEnv = await _compactionQueueEnvGet(segments, key);
    if (queueEnv != null) return queueEnv;
    if (_projectParticipates(key)) {
      final projectDoc = await _readTextOrNull(projectConfigPath) ?? '';
      final projectValue = _walk(_tryParse(projectDoc), segments);
      if (projectValue != null) {
        final stdio = _stdioServerRefusal(segments, projectValue);
        if (stdio != null) {
          return ConfigGetResult(
            key: key,
            found: false,
            notApplicable: _mcpStdioNote(stdio),
          );
        }
        return ConfigGetResult(
          key: key,
          found: true,
          display: _display(projectValue),
          scope: 'project',
          file: projectConfigPath,
        );
      }
    }
    final globalText = globalConfigPath == null
        ? ''
        : await _readTextOrNull(globalConfigPath!) ?? '';
    final globalValue = _walk(_tryParse(globalText), segments);
    if (globalValue != null) {
      final stdio = _stdioServerRefusal(segments, globalValue);
      if (stdio != null) {
        return ConfigGetResult(
          key: key,
          found: false,
          notApplicable: _mcpStdioNote(stdio),
        );
      }
      return ConfigGetResult(
        key: key,
        found: true,
        display: _display(globalValue),
        scope: 'global',
        file: globalConfigPath,
      );
    }
    // gh-2582 AC3: the compaction tuning knobs report the documented
    // default when every layer is silent.
    final tuning = await _compactionDefaultGet(segments, key);
    if (tuning != null) return tuning;
    return ConfigGetResult(key: key, found: false);
  }

  /// The `compaction.*` queue-entry and env channels (gh-2582 AC3).
  /// Null = neither layer carries the knob (the caller falls through to
  /// the files, then the default).
  Future<ConfigGetResult?> _compactionQueueEnvGet(
    List<String> segments,
    String key,
  ) async {
    final knob = _compactionKnobOf(segments);
    if (knob == null) return null;
    final active = await _queueActiveEntry();
    final (activeFile, activeEntry) = active ?? (null, null);
    final activeTuning = activeEntry?.compaction;
    // The block wins WHOLESALE (gh-2582): a present, non-empty block owns
    // every knob — an unset knob stays on the default curve, it does not
    // fall through to the file/env layers authored for another model.
    if (activeTuning != null && activeTuning.isNotEmpty) {
      final value = _knobValue(activeTuning, knob);
      return ConfigGetResult(
        key: key,
        found: true,
        display: value != null ? _display(value) : knobDefaults[knob]!,
        scope: 'queue',
        file: activeFile!,
      );
    }
    final envVar = knobEnvVars[knob]!;
    final envValue = environment?[envVar];
    if (envValue != null && envValue.trim().isNotEmpty) {
      return ConfigGetResult(
        key: key,
        found: true,
        display: envValue.trim(),
        scope: 'env',
        file: envVar,
      );
    }
    return null;
  }

  /// The documented default of a compaction tuning knob (the layer every
  /// silent channel falls to).
  Future<ConfigGetResult?> _compactionDefaultGet(
    List<String> segments,
    String key,
  ) async {
    final knob = _compactionKnobOf(segments);
    if (knob == null) return null;
    return ConfigGetResult(
      key: key,
      found: true,
      display: knobDefaults[knob]!,
      scope: 'default',
    );
  }

  /// The tuning-knob path of a `compaction.*` key (`softRatio`,
  /// `handOver.maxTokens`, …), or null when the key is not one of the
  /// six knobs — or not a knob key at all (the bare `compaction` top
  /// level walks the files like every other section; gh-2582 review r2:
  /// `segments.length < 2` must return null, never index `segments[1]`).
  static String? _compactionKnobOf(List<String> segments) {
    if (segments.first != 'compaction' ||
        segments.length < 2 ||
        segments.length > 3) {
      return null;
    }
    final knob = segments.length == 2
        ? segments[1]
        : '${segments[1]}.${segments[2]}';
    return knobEnvVars.containsKey(knob) ? knob : null;
  }

  static const knobEnvVars = <String, String>{
    'softRatio': faCompactionSoftRatioEnvVar,
    'triggerRatio': faCompactionTriggerRatioEnvVar,
    'reserveTokens': faCompactionReserveTokensEnvVar,
    'keepRecentTokens': faCompactionKeepRecentTokensEnvVar,
    'handOver.maxTokens': faCompactionHandOverMaxTokensEnvVar,
    'handOver.hysteresisTurns': faCompactionHandOverHysteresisEnvVar,
  };

  // gh-2582 review r2: the DEFAULT layer's stdout stays machine-readable
  // — a stable token per knob (the window-derived curves have no static
  // numeric answer; the handOver knobs do). The winning layer rides
  // stderr (`— source: default`).
  static const knobDefaults = <String, String>{
    'softRatio': 'default',
    'triggerRatio': 'default',
    'reserveTokens': 'default',
    'keepRecentTokens': 'default',
    'handOver.maxTokens': '8192',
    'handOver.hysteresisTurns': '3',
  };

  static Object? _knobValue(CompactionTuning? tuning, String knob) =>
      switch (knob) {
        'softRatio' => tuning?.softRatio,
        'triggerRatio' => tuning?.triggerRatio,
        'reserveTokens' => tuning?.reserveTokens,
        'keepRecentTokens' => tuning?.keepRecentTokens,
        'handOver.maxTokens' => tuning?.handOverMaxTokens,
        'handOver.hysteresisTurns' => tuning?.handOverHysteresisTurns,
        _ => null,
      };

  /// The resolved queue's SERVED (first non-skipped) entry + a source
  /// label, or null. The scope chain is the boot's own
  /// [resolveProviderQueueScopes] machinery (`FA_PROVIDERS_QUEUE` env >
  /// project `providersQueue:` > user one — gh-2582 review r2: never a
  /// second, drifting hand-rolled chain), and the entry is the chain's
  /// first SERVING one — the same keyless skip [collectKeyStack] applies
  /// at chain build, over the process environment (env wins; a
  /// secure-store-only key is beyond this static surface), so `get`
  /// names the entry `/compaction`'s `activeEntry` serves, not a dead
  /// keyless head. A present-but-invalid queue throws the boot's
  /// [ConfigException]: a ref entry in a yaml queue aborts boot (file
  /// scopes resolve no refs), so `get` must not succeed on it either.
  Future<StringProviderQueueEntryPair?> _queueActiveEntry() async {
    final envText = environment?['FA_PROVIDERS_QUEUE'];
    final globalText = globalConfigPath == null
        ? null
        : await _readTextOrNull(globalConfigPath!);
    final projectText = await _readTextOrNull(projectConfigPath);
    final inputs = <ProviderQueueScopeInput>[
      ProviderQueueScopeInput(
        scope: ProviderQueueScope.env,
        isPresent: envText != null && envText.trim().isNotEmpty,
        parse: envText == null || envText.trim().isEmpty
            ? null
            : parseProviderQueueEnv(envText),
      ),
      ...[
        for (final (scope, path, text) in [
          (ProviderQueueScope.project, projectConfigPath, projectText),
          if (globalText != null)
            (ProviderQueueScope.user, globalConfigPath ?? '', globalText),
        ])
          ?_queueScopeFromFile(scope, path, text),
      ],
    ];
    final resolution = resolveProviderQueueScopes(inputs);
    for (final entry in resolution.entries) {
      if (_entryServes(entry)) {
        return (_queueScopeLabels[resolution.scope]!, entry);
      }
    }
    return null;
  }

  /// Result labels for the queue scopes (the `file` field of the
  /// `queue`-scoped [ConfigGetResult] — the stderr provenance names it).
  static const _queueScopeLabels = <ProviderQueueScope, String>{
    ProviderQueueScope.env: 'FA_PROVIDERS_QUEUE env',
    ProviderQueueScope.project: 'project .fah/config.yaml',
    ProviderQueueScope.user: 'user ~/.fah/config.yaml',
  };

  /// The file queue's scope input (present = the section exists), parsed
  /// with the boot's strictness: NO ref resolver — the boot's file
  /// scopes pass none either, so a `{"ref": …}` entry throws the same
  /// [ConfigException] here it throws at boot.
  ProviderQueueScopeInput? _queueScopeFromFile(
    ProviderQueueScope scope,
    String path,
    String? text,
  ) {
    if (text == null) return null;
    final Object? doc = _tryParse(text);
    final section = doc is Map ? doc['providersQueue'] : null;
    if (section == null) return null;
    return ProviderQueueScopeInput(
      scope: scope,
      isPresent: true,
      parse: parseProviderQueueYaml(section, source: path),
    );
  }

  /// The chain-build serving predicate over the process environment:
  /// the entry serves when its key env (the `chatgpt-codex` default
  /// Keychain slot included) or its refresh-token env resolves —
  /// otherwise the boot's chain skips it and the served entry is the
  /// next one.
  bool _entryServes(ProviderQueueEntry entry) {
    final env = environment ?? const <String, String>{};
    final keyEnv =
        entry.apiKeyEnv ??
        (entry.providerType == 'chatgpt-codex'
            ? chatGptOAuthCredentialsEnvName
            : null);
    if (keyEnv != null && collectKeyStack(env, keyEnv).isNotEmpty) return true;
    final refreshEnv = entry.refreshTokenEnv;
    return refreshEnv != null &&
        entry.providerType == 'chatgpt-codex' &&
        (env[refreshEnv] ?? '').trim().isNotEmpty;
  }

  /// The file a write to [segments] in the resolved [scope] lands in,
  /// with the resolved scope. Refuses user-file-only sections requested
  /// in project scope and hosts with no global file (issue #29 AC11/E13).
  Future<StringConfigScopePair> _resolveWriteFile(
    List<String> segments,
    ConfigScope? scope, {
    required String key,
  }) async {
    final resolved = await resolveWriteScope(scope, key: key);
    if (resolved == ConfigScope.project && !_projectParticipates(key)) {
      final ofAgent = segments.first == 'agent'
          ? ' (of `agent.*` only agent.contextWindowCap)'
          : '';
      throw ConfigException(
        '"$key" is only read from the user file — the project '
        'file participates in ${_projectSections.join('/')}'
        '$ofAgent only. Write it '
        'to the user file: fa config set $key <value> --global',
      );
    }
    final file = switch (resolved) {
      ConfigScope.project => projectConfigPath,
      ConfigScope.global => globalConfigPath,
    };
    if (file == null) {
      throw const ConfigException(
        'global scope unavailable on this host (no home directory)',
      );
    }
    return (file, resolved);
  }

  /// Writes [value] (rendered as a YAML scalar) at the dotted [key] in the
  /// resolved scope file. The edited text is validated with the real
  /// parsers BEFORE the write, so a bad value throws and nothing is
  /// persisted. Missing files are created with the minimal section (never a
  /// half-written document).
  Future<ConfigSetResult> set(
    String key,
    String value, {
    ConfigScope? scope,
  }) async {
    final segments = _parseKey(key);
    _validateSetValue(segments, key, value);
    final (file, resolved) = await _resolveWriteFile(segments, scope, key: key);
    final text = await _readTextOrNull(file) ?? '';
    final oldDisplay = _lookupDisplay(text, segments) ?? '(absent)';
    // A JSON array/object value renders as a yaml block (list-valued keys
    // — `customProviders`, the `roles:` chains, `redact:` lists); any
    // other value is the single scalar line `upsertYamlPath` always wrote.
    final leafLines = configLeafLines(value, depth: segments.length - 1);
    final edited = _upsertWithHostRepair(text, segments, leafLines);
    // New or previously newline-less files still end with a newline.
    final normalized = edited.isEmpty || edited.endsWith('\n')
        ? edited
        : '$edited\n';
    await _validateAndWrite(file, normalized);
    return ConfigSetResult(
      key: key,
      file: file,
      scope: resolved.name,
      oldDisplay: oldDisplay,
      newDisplay: value,
      application: applicationNote(segments.first),
    );
  }

  void _validateSetValue(List<String> segments, String key, String value) {
    if (_isHostWebToolSection(segments) && _tryDecodeJson(value) is! Map) {
      throw ConfigException(
        '"${segments.join('.')}" expects a JSON object with an HTTPS url, '
        'for example {"url":"https://api.aiin.by/v1/web/fetch"}',
      );
    }
    if (value.trim().isEmpty) {
      throw ConfigException(
        'empty value for "$key" — removing a key is a manual file edit',
      );
    }
    // Platform-inapplicable keys are refused with the host-capability
    // reason — never written as dead config (issue #29 AC11/E13).
    final stdio = _stdioServerRefusal(segments, _tryDecodeJson(value));
    if (stdio != null) {
      throw ConfigException(_mcpStdioNote(stdio));
    }
  }

  String _upsertWithHostRepair(
    String text,
    List<String> segments,
    List<String> leafLines,
  ) {
    try {
      return upsertYamlPath(text, segments, leafLines);
    } on ConfigException catch (error) {
      return _repairLegacyHostScalar(text, segments, leafLines, error);
    }
  }

  String _repairLegacyHostScalar(
    String text,
    List<String> segments,
    List<String> leafLines,
    ConfigException original,
  ) {
    final canRepair = _isHostWebToolUrl(segments);
    final parent = canRepair
        ? _walk(_tryParse(text), segments.sublist(0, 2))
        : null;
    if (!canRepair ||
        parent == null ||
        parent is YamlMap ||
        parent is YamlList) {
      throw original;
    }
    // Older agent runs could write `tools.webFetch: true`, after which the
    // documented `tools.webFetch.url` correction could not descend into the
    // scalar. Replace only that legacy host-transport scalar, preserving
    // every sibling under `tools:`.
    return upsertYamlPath(
      removeYamlPath(text, segments.sublist(0, 2)),
      segments,
      leafLines,
    );
  }

  Future<void> _validateAndWrite(String file, String normalized) async {
    // Never persist a file the next boot would reject.
    final errors = <ConfigDiagnostic>[];
    _collectDiagnostics(normalized, file, errors, <ConfigDiagnostic>[]);
    if (errors.isNotEmpty) {
      throw ConfigException(errors.map((e) => e.message).join('; '));
    }
    switch (await env.writeFile(file, normalized)) {
      case Err(:final error):
        throw ConfigException('cannot write $file: $error');
      case Ok():
        break;
    }
  }

  /// Resolves the write scope: an explicit [scope] wins. By default the
  /// project-capable sections (memory/cube/tools) belong in the project
  /// file (created when absent); everything else belongs in the user file.
  Future<ConfigScope> resolveWriteScope(
    ConfigScope? scope, {
    String? key,
  }) async {
    if (scope != null) return scope;
    if (key != null && _projectParticipates(key)) {
      return ConfigScope.project;
    }
    return ConfigScope.global;
  }

  /// Whether a decoded MCP server [entry] needs host process spawning —
  /// any `command`/`args` member — versus a remote (`url`) entry, which
  /// stays configurable on every host.
  static bool _isStdioEntry(Object? entry) =>
      entry is Map &&
      (entry.containsKey('command') || entry.containsKey('args'));

  /// The server id when [segments] names an MCP path that requires host
  /// process spawning on a host without it: a stdio member leaf, a whole
  /// server entry whose [candidate] declares `command`/`args`, or — for
  /// whole-section paths — any stdio entry inside the parsed section
  /// content. Content, not path depth, decides (issue #29 AC11/E13:
  /// `config set mcp '{...}'` must not write dead stdio servers on web).
  /// Null when the path resolves fine here. [candidate] is the resolved
  /// value on `get`, the decoded JSON value on `set`.
  String? _stdioServerRefusal(List<String> segments, [Object? candidate]) {
    if (supportsProcesses || segments.isEmpty || segments.first != 'mcp') {
      return null;
    }
    return _leafStdioRefusal(segments) ??
        _entryStdioRefusal(segments, candidate) ??
        _sectionStdioRefusal(segments, candidate);
  }

  /// Path-shape rule: a stdio member leaf is refused whether or not a
  /// value exists — the host capability is value-independent.
  String? _leafStdioRefusal(List<String> segments) =>
      segments.length > 3 &&
          segments[1] == 'servers' &&
          _processBoundMembers.contains(segments.last)
      ? segments[2]
      : null;

  /// Single-entry rule (`mcp.servers.<id>`): refused when the resolved
  /// entry itself needs process spawning.
  String? _entryStdioRefusal(List<String> segments, Object? candidate) =>
      segments.length == 3 && _isStdioEntry(candidate) ? segments[2] : null;

  /// Whole-section rule (`mcp`, `mcp.servers`): the decoded CONTENT is
  /// inspected — path depth alone must not bypass the capability check
  /// (AC11/E13: `config set mcp '{...}'` must not write dead stdio
  /// servers on a web/iOS host). Content without `servers`, or non-map
  /// content, passes the guard.
  String? _sectionStdioRefusal(List<String> segments, Object? candidate) {
    if (segments.length > 2 || candidate is! Map) return null;
    final servers = segments.length == 1 ? candidate['servers'] : candidate;
    if (servers is! Map) return null;
    for (final entry in servers.entries) {
      if (_isStdioEntry(entry.value)) return entry.key.toString();
    }
    return null;
  }

  /// The named "not applicable on this host" answer for stdio server [id].
  String _mcpStdioNote(String id) =>
      'mcp stdio server "$id" is not applicable on this host (no process '
      'spawning) — configure a remote server via `mcp.servers.$id.url` '
      'instead';

  /// The config file locations and whether each exists.
  Future<List<ConfigPathInfo>> paths() async {
    Future<ConfigPathInfo> entry(String label, String path) async =>
        ConfigPathInfo(label, path, await _exists(path));
    return [
      if (homeDir != null)
        await entry('global config', '$homeDir/.fah/config.yaml')
      else
        const ConfigPathInfo(
          'global config',
          '~/.fah/config.yaml (no home directory on this host)',
          false,
        ),
      await entry('project config', projectConfigPath),
      await entry('project rules', '${env.cwd}/.fah/rules.yaml'),
      await entry('project lsp', '${env.cwd}/.fah/lsp.json'),
      await entry('project packages', '${env.cwd}/.fah/packages.yaml'),
      if (homeDir != null)
        await entry('dap config', '$homeDir/.dap/config.json'),
    ];
  }

  /// Warnings for config that cannot run on this host (issue #29 AC11):
  /// MCP stdio servers on a host without process spawning are dead config
  /// there — reported, never silently ignored.
  void _collectHostWarnings(
    YamlMap? doc,
    String label,
    List<ConfigDiagnostic> warnings,
  ) {
    if (supportsProcesses || doc == null) return;
    final mcp = doc['mcp'];
    final servers = mcp is YamlMap ? mcp['servers'] : null;
    if (servers is! YamlMap) return;
    for (final entry in servers.entries) {
      final server = entry.value;
      if (server is YamlMap && server.containsKey('command')) {
        warnings.add(
          ConfigDiagnostic(
            label,
            'mcp stdio server "${entry.key}" cannot run on this host (no '
            'process spawning) — dead config here',
          ),
        );
      }
    }
  }

  // ---------------------------------------------------------------------

  Future<bool> _exists(String path) async {
    final result = await env.exists(path);
    return switch (result) {
      Ok(:final value) => value,
      Err() => false,
    };
  }

  /// The file text, or null when the file does not exist. Other read
  /// failures surface as [ConfigException] — silently editing a file we
  /// could not read would destroy config.
  Future<String?> _readTextOrNull(String path) async {
    if (!await _exists(path)) return null;
    final result = await env.readTextFile(path);
    switch (result) {
      case Ok(:final value):
        return value;
      case Err(:final error):
        throw ConfigException('cannot read $path: $error');
    }
  }

  /// A syntactically broken document parses as null — callers degrade
  /// cleanly (check reports the syntax error via [_collectDiagnostics]; get
  /// answers "not set"; set refuses to persist). Never let the raw
  /// [YamlException] escape: a config-repair surface must survive exactly
  /// this input.
  static YamlMap? _tryParse(String text) {
    if (text.trim().isEmpty) return null;
    try {
      final doc = loadYaml(text);
      return doc is YamlMap ? doc : null;
    } on YamlException {
      return null;
    }
  }

  /// Lexical spelling of [path] for the cwd == home guard: duplicate
  /// slashes collapse, so a `$HOME`/cwd carrying a trailing slash (some
  /// PAM setups compose `/home/user/`) still compares equal to its
  /// canonical form — without this the guard misses and the same file is
  /// validated twice, warning user-only keys as dead config (gh-1573).
  /// Lexical only — the service has no `dart:io`, so symlink resolution
  /// stays the host's job.
  static String _normalizePath(String path) =>
      path.replaceAll(RegExp('//+'), '/');

  /// Parses [key] into non-empty dotted segments.
  List<String> _parseKey(String key) {
    final segments = key.split('.').map((s) => s.trim()).toList();
    if (segments.any((s) => s.isEmpty)) {
      throw ConfigException(
        'invalid config key: "$key" (dotted path expected)',
      );
    }
    return segments;
  }

  /// Walks [segments] through [doc]; null when any hop is missing.
  static Object? _walk(YamlMap? doc, List<String> segments) {
    Object? node = doc;
    for (final segment in segments) {
      if (node is! YamlMap) return null;
      node = node[segment];
    }
    return node;
  }

  /// The JSON-decoded [value], or null when it is not valid JSON (a plain
  /// yaml scalar — the strict-section validators judge those).
  static Object? _tryDecodeJson(String value) {
    try {
      return jsonDecode(value);
    } on FormatException {
      return null;
    }
  }

  /// The display form of an existing value at [segments] in [text], or null
  /// when the path is absent.
  String? _lookupDisplay(String text, List<String> segments) {
    final doc = _tryParse(text);
    if (doc == null) return null;
    final value = _walk(doc, segments);
    return value == null ? null : _display(value);
  }

  /// Scalars verbatim; collections compact JSON (valid YAML stays readable).
  static String _display(Object? value) => switch (value) {
    YamlScalar() => '${value.value}',
    YamlList() => jsonEncode(value.value),
    YamlMap() => jsonEncode(value.value),
    List() || Map() => jsonEncode(value),
    _ => '$value',
  };
}

bool _isHostWebToolName(String value) =>
    value == 'webFetch' || value == 'webSearch';

bool _isHostWebToolSection(List<String> segments) =>
    segments.length == 2 &&
    segments.first == 'tools' &&
    _isHostWebToolName(segments[1]);

bool _isHostWebToolUrl(List<String> segments) =>
    segments.length == 3 &&
    segments.first == 'tools' &&
    _isHostWebToolName(segments[1]) &&
    segments[2] == 'url';

/// Renders [raw] as a YAML scalar: booleans/numbers verbatim, plain-safe
/// strings unquoted, everything else JSON-quoted (a JSON string is a valid
/// YAML double-quoted scalar — the same convention the `prompts:` section
/// uses).
String renderYamlScalar(String raw) {
  if (raw == 'true' || raw == 'false' || raw == 'null' || raw == '~') {
    return raw;
  }
  if (int.tryParse(raw) != null) return raw;
  if (double.tryParse(raw) != null) return raw;
  final plainSafe = RegExp(r'^[A-Za-z0-9_.~][A-Za-z0-9_./@+-]*$');
  final uri = RegExp(r'^[a-z][a-z0-9+.-]*://\S*$');
  return plainSafe.hasMatch(raw) || uri.hasMatch(raw) ? raw : jsonEncode(raw);
}

/// Edits [text] so the dotted [segments] path carries [leafLines] (one
/// scalar line, or a multi-line yaml block), keeping every unrelated line
/// (including comments) byte-identical:
///
/// - an existing scalar line is rewritten in place, preserving a trailing
///   ` # comment`;
/// - an existing block (or scalar replaced by a block) is swapped for
///   [leafLines], leaving the rest of the parent block untouched;
/// - a missing key is inserted at the top of its parent's block;
/// - a missing top-level section is appended at the end of the file;
/// - descending into an inline scalar is a [ConfigException] (type clash).
///
/// Split into a per-segment scan helper to stay under the repo's CRAP
/// ratchet (crap4dart threshold 12).
String upsertYamlPath(
  String text,
  List<String> segments,
  List<String> leafLines,
) {
  final hadTrailingNewline = text.endsWith('\n');
  final lines = text.isEmpty
      ? <String>[]
      : (hadTrailingNewline ? text.substring(0, text.length - 1) : text).split(
          '\n',
        );
  var cursor = 0;
  for (var depth = 0; depth < segments.length; depth++) {
    final found = _findKeyLine(lines, segments, depth, cursor);
    if (found < 0) {
      return _insertChain(
        lines,
        segments,
        depth,
        cursor,
        leafLines,
        hadTrailingNewline,
      );
    }
    if (depth == segments.length - 1) {
      return _replaceLeaf(
        lines,
        segments[depth],
        depth,
        found,
        leafLines,
        hadTrailingNewline,
      );
    }
    final inline = _inlineValue(lines[found]);
    if (inline != null && inline.isNotEmpty) {
      throw ConfigException(
        '"${segments.sublist(0, depth + 1).join('.')}" is a scalar — '
        'cannot set a deeper key under it',
      );
    }
    cursor = found + 1;
  }
  // Unreachable: the leaf always returns inside the loop.
  throw StateError('upsertYamlPath fell through');
}

/// Edits [text] so the dotted [segments] path is REMOVED, keeping every
/// unrelated line byte-identical:
///
/// - the leaf key line and its block body are deleted;
/// - an ancestor whose block becomes empty is deleted too (a removed last
///   leaf under `models.overrides.zai.glm` drops the emptied `glm:` /
///   `zai:` blocks up the chain);
/// - a missing path is a no-op.
///
/// Same line-scan rules as [upsertYamlPath] (the CRAP ratchet split those
/// helpers out; this one shares them).
String removeYamlPath(String text, List<String> segments) {
  if (segments.isEmpty) return text;
  final hadTrailingNewline = text.endsWith('\n');
  final lines = text.isEmpty
      ? <String>[]
      : (hadTrailingNewline ? text.substring(0, text.length - 1) : text).split(
          '\n',
        );
  final foundAt = <int>[];
  var cursor = 0;
  for (var depth = 0; depth < segments.length; depth++) {
    final found = _findKeyLine(lines, segments, depth, cursor);
    if (found < 0) return text; // absent path — nothing to remove
    foundAt.add(found);
    cursor = found + 1;
  }
  // Delete deepest-first: the leaf's block body, then emptied ancestors.
  for (var depth = segments.length - 1; depth >= 0; depth--) {
    final keyLine = foundAt[depth];
    final end = _blockEnd(lines, keyLine, depth);
    lines.removeRange(keyLine, end);
    // An emptied ancestor block: the parent key line now carries no body.
    if (depth > 0) {
      final parentLine = foundAt[depth - 1];
      if (_blockEnd(lines, parentLine, depth - 1) == parentLine + 1) {
        continue; // loop's next iteration removes the emptied parent
      }
      break;
    }
  }
  return _join(lines, hadTrailingNewline);
}

/// The index of the line declaring `segments[depth]` at [cursor]'s block
/// level, or -1. The scan stops when the indentation backs out of the
/// parent block. A key matches in EVERY on-disk spelling of the SAME
/// mapping key — the bare form, the `jsonEncode`-double-quoted form the
/// typed emitters render (`models.overrides` providers/model ids,
/// `models.custom` names — `ModelCapabilityOverrides.toYaml`), and the
/// single-quoted form hand-edited files use (`'copilot':` ≡ `copilot:` —
/// the gh-1787 rework review); missing any of them inserts a duplicate
/// chain whose pre-write parse throws
/// `YamlException: Duplicate mapping key` (gh-1787).
int _findKeyLine(
  List<String> lines,
  List<String> segments,
  int depth,
  int cursor,
) {
  final indent = '  ' * depth;
  final tail = r':(\s.*)?$';
  final key = RegExp.escape(segments[depth]);
  final doubleQuoted = RegExp.escape(jsonEncode(segments[depth]));
  final singleQuoted = RegExp.escape(_singleQuotedKey(segments[depth]));
  final pattern = RegExp(
    '^${RegExp.escape(indent)}(?:$key|$doubleQuoted|$singleQuoted)$tail',
  );
  for (var i = cursor; i < lines.length; i++) {
    if (_indentOf(lines[i]) < depth * 2 && i > cursor) break;
    if (pattern.hasMatch(lines[i])) return i;
  }
  return -1;
}

/// Whether a single [leafLines] entry may ride the `key: value` line.
/// A rendered block entry (a `- item` sequence line — dash SPACE, the
/// yaml sequence indicator — or a bare `-`) must go under a bare `key:`
/// line — gluing it inline produced invalid yaml for one-element
/// lists/maps. A negative number scalar (`-1`) is NOT an entry: the
/// plain `startsWith('-')` check corrupted every nested scalar upsert
/// with a negative value (issue #393 retry knobs).
bool _inlineSafeLine(String line) {
  final trimmed = line.trim();
  if (trimmed.startsWith('- ') || trimmed == '-') return false;
  // An indented line is a block map entry; flow-empties stay inline-safe.
  if (line != trimmed) return false;
  return true;
}

/// Inserts the missing `segments[depth..]` chain — at EOF for a new
/// top-level section, otherwise at the top of the parent's block — and
/// returns the joined text.
///
/// The inserted keys share the parent block's key spelling (gh-1787): a
/// block the typed emitters render with quoted keys (`"copilot":` —
/// `ModelCapabilityOverrides.toYaml`) grows a quoted key, never a bare
/// duplicate that the yaml parser reads as a SECOND mapping entry (the
/// duplicate threw `YamlException: Duplicate mapping key` at the pre-
/// write validation, and the write never landed). Per level (gh-1787
/// rework review): only the FIRST inserted level has real siblings — it
/// takes the parent block's spelling; every deeper fresh level has no
/// visible children and stays bare (the legacy shape).
String _insertChain(
  List<String> lines,
  List<String> segments,
  int depth,
  int cursor,
  List<String> leafLines,
  bool hadTrailingNewline,
) {
  final insertAt = _topLevelInsertAt(lines, depth, cursor);
  final childSpelling = depth > 0
      ? _childKeySpelling(lines, cursor - 1, depth)
      : _bareKey;
  String spelling(String key, int level) =>
      level == depth ? childSpelling(key) : key;
  var at = insertAt;
  for (var d = depth; d < segments.length; d++) {
    final isLeaf = d == segments.length - 1;
    if (isLeaf && leafLines.length == 1 && _inlineSafeLine(leafLines[0])) {
      lines.insert(
        at,
        '${'  ' * d}${spelling(segments[d], d)}: ${leafLines[0]}',
      );
      break;
    }
    lines.insert(at++, '${'  ' * d}${spelling(segments[d], d)}:');
    if (isLeaf) {
      for (final line in leafLines) {
        lines.insert(at++, line);
      }
    }
  }
  return _join(lines, hadTrailingNewline);
}

/// The index a missing-chain insert starts at: the top of the parent's
/// block for a nested level; EOF for a new top-level section, after
/// appending the blank separator line that keeps it off the last entry.
/// Split out of [_insertChain] to keep it under the repo's CRAP ratchet
/// (crap4dart threshold 12 — the method has no headroom at CC 12).
int _topLevelInsertAt(List<String> lines, int depth, int cursor) {
  if (depth > 0) return cursor;
  if (lines.isNotEmpty && lines.last.trim().isNotEmpty) {
    lines.add('');
  }
  return lines.length;
}

/// The bare spelling (the identity) — the legacy shape for a block whose
/// visible children carry no quotes.
String _bareKey(String key) => key;

/// The single-quoted spelling of a yaml mapping key (`'key':`): legal
/// yaml spelling the SAME mapping key as the bare form — the hand-edited
/// shape the gh-1787 rework review flagged (`'copilot':` ≡ `copilot:`).
/// A literal single quote inside is doubled (`''`), the yaml
/// single-quoted escape — the spelling a single-quoted emitter renders.
String _singleQuotedKey(String key) => "'${key.replaceAll("'", "''")}'";

/// The key spelling the visible children of the block opened at
/// [parentLine] use, as a key renderer: `"key":` (jsonEncode — the typed
/// emitters' shape), `'key':` (the hand-edited single-quoted shape — the
/// same yaml mapping key), or bare. The first non-comment key line at
/// [childDepth]'s exact indent decides; grandchildren are skipped, a
/// dedent ends the block. A parent with no visible children (fresh
/// section) stays bare — the legacy shape.
String Function(String) _childKeySpelling(
  List<String> lines,
  int parentLine,
  int childDepth,
) {
  final indent = '  ' * childDepth;
  for (var i = parentLine + 1; i < lines.length; i++) {
    final line = lines[i];
    if (line.trim().isEmpty || _indentOf(line) > childDepth * 2) continue;
    if (_indentOf(line) < childDepth * 2) return _bareKey;
    if (line.startsWith('$indent#')) continue;
    if (line.startsWith('$indent"')) return (key) => jsonEncode(key);
    if (line.startsWith("$indent'")) return _singleQuotedKey;
    return _bareKey;
  }
  return _bareKey;
}

/// Swaps the leaf key line at [found] for [leafLines]: a single line keeps
/// the key's trailing comment inline, a block replaces the key's old body
/// (scalar or nested block) up to the parent's dedent.
String _replaceLeaf(
  List<String> lines,
  String key,
  int depth,
  int found,
  List<String> leafLines,
  bool hadTrailingNewline,
) {
  final indent = '  ' * depth;
  final comment = _trailingComment(lines[found]);
  // The found line's own spelling is preserved (gh-1787): a quoted key
  // line is rewritten quoted — the edit stays byte-stable within its
  // block's style instead of flipping the key to the bare form. Both
  // quoted spellings of the SAME key are recognized (gh-1787 rework
  // review): the emitters' jsonEncode form and the hand-edited
  // single-quoted form.
  final raw = lines[found];
  final String keyText;
  if (raw.startsWith('$indent"')) {
    keyText = jsonEncode(key);
  } else if (raw.startsWith("$indent'")) {
    keyText = _singleQuotedKey(key);
  } else {
    keyText = key;
  }
  if (leafLines.length == 1 && _inlineSafeLine(leafLines[0])) {
    lines[found] = '$indent$keyText: ${leafLines[0]}$comment';
    return _join(lines, hadTrailingNewline);
  }
  lines[found] = '$indent$keyText:$comment';
  final end = _blockEnd(lines, found, depth);
  lines.removeRange(found + 1, end);
  for (var i = 0; i < leafLines.length; i++) {
    lines.insert(found + 1 + i, leafLines[i]);
  }
  return _join(lines, hadTrailingNewline);
}

/// The index after the last line of the block body under the key line at
/// [keyLine] (indent [depth]); blank lines inside the block are consumed,
/// a blank line separating it from the next section is kept.
int _blockEnd(List<String> lines, int keyLine, int depth) {
  var end = keyLine + 1;
  while (end < lines.length) {
    final line = lines[end];
    if (_indentOf(line) > depth * 2) {
      end++;
      continue;
    }
    if (line.trim().isEmpty) {
      final next = end + 1 < lines.length ? lines[end + 1] : '';
      if (next.isEmpty || _indentOf(next) > depth * 2) {
        end++;
        continue;
      }
    }
    break;
  }
  return end;
}

/// The leaf value lines for a config value: a JSON array/object renders
/// as a yaml block under the key (list-valued keys — `customProviders`,
/// the `roles:` chains, `redact:` lists); anything else stays the single
/// scalar line `renderYamlScalar` always wrote. Shared by `config set`
/// and the settings flows' surgical upsert.
List<String> configLeafLines(String value, {required int depth}) {
  final raw = value.trim();
  if (!raw.startsWith('[') && !raw.startsWith('{')) {
    return [renderYamlScalar(value)];
  }
  final Object? decoded;
  try {
    decoded = jsonDecode(raw);
  } on FormatException {
    return [renderYamlScalar(value)];
  }
  if (decoded is! List && decoded is! Map) {
    return [renderYamlScalar(value)];
  }
  return _renderBlockLines(decoded, keyIndent: depth * 2);
}

/// Renders a JSON-decoded [node] as the yaml block lines placed under a
/// `key:` line indented [keyIndent] spaces (block sequences sit one level
/// deeper, list-item map keys continue two deeper). An empty list or map
/// renders as the flow `[]` / `{}` — block style cannot express empty.
List<String> _renderBlockLines(Object? node, {required int keyIndent}) {
  final child = ' ' * (keyIndent + 2);
  if (node is List) {
    if (node.isEmpty) return const ['[]'];
    return [for (final element in node) ..._listItemLines(element, child)];
  }
  if (node is Map) {
    if (node.isEmpty) return const ['{}'];
    return _mapLines(node, child);
  }
  return [renderYamlScalar('$node')];
}

/// The lines of one `- ` list item at [indent]; a map item opens on the
/// dash line, deeper nesting continues below it.
List<String> _listItemLines(Object? element, String indent) {
  if (element is List) {
    // ponytail: lists nested directly in lists render as flow JSON —
    // valid yaml no config section uses; recurse if one ever does.
    return ['$indent- ${jsonEncode(element)}'];
  }
  if (element is Map) {
    return element.isEmpty
        ? ['$indent- {}']
        : _mapLines(element, '$indent  ', '$indent- ');
  }
  return ['$indent- ${renderYamlScalar('$element')}'];
}

/// A mapping's lines: the first entry carries [firstPrefix] (the `- ` of a
/// list item), the rest [indent]; map/list values continue one level down.
List<String> _mapLines(Map node, String indent, [String? firstPrefix]) {
  final lines = <String>[];
  var first = true;
  for (final entry in node.entries) {
    final prefix = first ? (firstPrefix ?? indent) : indent;
    first = false;
    final value = entry.value;
    if (value is List || value is Map) {
      lines.add('$prefix${entry.key}:');
      lines.addAll(_renderBlockLines(value, keyIndent: indent.length));
    } else {
      lines.add('$prefix${entry.key}: ${renderYamlScalar('$value')}');
    }
  }
  return lines;
}

int _indentOf(String line) {
  var count = 0;
  while (count < line.length && line[count] == ' ') {
    count++;
  }
  return count;
}

String _join(List<String> lines, bool trailingNewline) =>
    lines.isEmpty ? '' : '${lines.join('\n')}${trailingNewline ? '\n' : ''}';

/// The ` # ...` tail of a `key: value # comment` line, quote-free comments
/// only (a quoted value containing ` #` is left alone rather than
/// mis-split).
String _trailingComment(String line) {
  final match = RegExp('\\s+#[^\']*\$').firstMatch(line);
  return match == null ? '' : match.group(0)!;
}

/// The inline value of a `key: value` line (null when the line declares a
/// nested block), comments stripped.
String? _inlineValue(String line) {
  var colon = line.indexOf(':');
  // A quoted key (`"m:1":` — the typed emitters' jsonEncode shape) may
  // carry colons INSIDE the quotes; the value colon is the one after the
  // closing quote (gh-1787, same quoted-key class as `_findKeyLine`).
  final firstChar = line.trimLeft().isEmpty ? '' : line.trimLeft()[0];
  if (firstChar == '"') {
    final closing = _closingQuote(line, line.indexOf('"'));
    if (closing >= 0 &&
        closing + 1 < line.length &&
        line.startsWith(':', closing + 1)) {
      colon = closing + 1;
    }
  }
  if (colon < 0) return null;
  var value = line.substring(colon + 1);
  final comment = RegExp('\\s+#[^\']*\$').firstMatch(value);
  if (comment != null) value = value.substring(0, comment.start);
  return value.trim();
}

/// The index of the quote closing the one opening at [open] (skipping
/// `\"` escapes), or -1.
int _closingQuote(String line, int open) {
  if (open < 0) return -1;
  for (var i = open + 1; i < line.length; i++) {
    if (line[i] == '\\') {
      i++;
      continue;
    }
    if (line[i] == '"') return i;
  }
  return -1;
}

/// Whether/when a change to a config section applies at runtime — the
/// per-key dispatch is a data map, not a switch (CRAP ratchet).
const _applicationNotes = <String, String>{
  'memory':
      'applies live — the memory controller re-reads the section on the next '
      'memory operation',
  'tools':
      'applies live after /tools reload (and for every session started after '
      'the change)',
  'mcp': 'applies live after /mcp reload',
  'cube': 'applies live via /cube reload, otherwise at next boot',
  'compaction': 'applies at the next compaction (session override: flag)',
  // gh-1746: the retention sweep runs at boot only — a save can never
  // retro-enforce it mid-session.
  'sessions': 'applies at next boot (the sweep runs before the session opens)',
  'ttsr':
      'rule edits apply live when the stream-rule engine is running, '
      'otherwise at next boot (issue #392)',
  // Issue #395: the flow republishes the process-wide registry global on
  // every write, so the request build picks the change up immediately.
  'images': 'applies to the next request build',
  // Issue #397: the flow re-arms the session's sleep-prevention
  // assertion from the saved section on every write (hosts with a power
  // runner; without one there is no assertion to re-arm at all).
  'power':
      'applies live — the session re-arms its sleep-prevention assertion '
      'from the saved file',
  // Issue #279: the session theme switches live on write (`/theme` runs
  // the same persist + switch flow); a hand-edit applies at next boot.
  'tui': 'applies live via /theme, otherwise at next boot',
  // gh-1426: the Model capabilities flow reinstalls the process-wide
  // override layer, re-syncs the live ModelsConfig, and refreshes the
  // roles resolver on every write (E6 reload-after-write) — the NEXT
  // model build picks the edit up live, and since issue #1515 a pin
  // naming the ACTIVE model rebuilds that model on the spot.
  'models':
      'applies live to the next model build — a pin naming the active '
      'model rebuilds it immediately',
  // Issue #394: the boot-built Agent keeps the cap it was constructed
  // with (the loop's over-window guard reads its config field); the
  // running session never re-reads the yaml.
  'agent': 'applies at next boot — the running session keeps its boot cap',
};

/// Whether/when a change to [section] applies at runtime.
String applicationNote(String section) =>
    _applicationNotes[section] ?? 'applies at next boot';

/// The strict `redact:` section validator, shared by `check`, `set` and
/// the settings flow (issue #391). [RedactionConfig.fromYaml] is tolerant
/// for booleans and numbers, but an invalid allowlist regex throws a bare
/// FormatException mid-parse — wrapped here so every caller surfaces the
/// parser's verbatim message as a [ConfigException] instead of crashing
/// (a `config set redact.allowlist` used to escape the diagnostics pass
/// uncaught).
void validateRedactSection(Object? value) {
  try {
    RedactionConfig.fromYaml(value is Map<dynamic, dynamic> ? value : null);
  } on ConfigException {
    rethrow;
  } on Object catch (error) {
    throw ConfigException(error.toString());
  }
}

/// Collects diagnostics for one config file: syntax errors, unknown keys
/// (warnings), strict-section schema errors and bad scalars (errors).
///
/// Kept as three small functions so each stays under the repo's CRAP
/// ratchet (crap4dart, threshold 12) — the per-key dispatch is a data map,
/// not a switch.
void _collectDiagnostics(
  String text,
  String label,
  List<ConfigDiagnostic> errors,
  List<ConfigDiagnostic> warnings,
) {
  final doc = _parseOrReport(text, label, errors);
  if (doc == null) return;
  var rolesChecked = false;
  for (final keyNode in doc.keys) {
    final key = '$keyNode';
    if (!configTopLevelKeys.contains(key)) {
      warnings.add(
        ConfigDiagnostic(
          label,
          'unknown top-level key "$key" (ignored by the runtime)',
        ),
      );
      continue;
    }
    try {
      rolesChecked = _validateTopLevelEntry(
        doc,
        key,
        doc[keyNode],
        label,
        rolesChecked,
      );
    } on ConfigException catch (error) {
      errors.add(ConfigDiagnostic(label, '$key: ${error.message}'));
    }
  }
}

/// Parses [text], reporting syntax / root-shape problems into [errors].
/// Null when no usable document remains (absent file or reported error).
YamlMap? _parseOrReport(
  String text,
  String label,
  List<ConfigDiagnostic> errors,
) {
  if (text.trim().isEmpty) return null;
  try {
    final parsed = loadYaml(text);
    if (parsed is YamlMap) return parsed;
  } on YamlException catch (error) {
    errors.add(ConfigDiagnostic(label, 'invalid yaml: ${error.message}'));
    return null;
  }
  errors.add(ConfigDiagnostic(label, 'config root must be a yaml map'));
  return null;
}

/// Validates one known top-level [key]; returns the (possibly advanced)
/// roles-group flag. Throws [ConfigException] on invalid content — the
/// caller records it as a named error.
bool _validateTopLevelEntry(
  YamlMap doc,
  String key,
  Object? value,
  String label,
  bool rolesChecked,
) {
  if (_rolesGroupKeys.contains(key)) {
    // The group parses together, one pass over the whole document.
    if (rolesChecked) return true;
    ModelRolesConfig.fromYaml(doc);
    return true;
  }
  if (_scalarKeys.contains(key)) {
    // The yaml package hands back plain String scalars (older versions
    // wrap them in YamlScalar) - accept both.
    final scalar = value is YamlScalar ? value.value : value;
    if (scalar is! String || scalar.isEmpty) {
      throw ConfigException('must be a non-empty string');
    }
    return rolesChecked;
  }
  if (key == 'allowedTools') {
    if (value != null && value is! YamlList) {
      throw ConfigException('must be a list of tool names');
    }
    return rolesChecked;
  }
  _sectionValidators[key]?.call(value, label);
  return rolesChecked;
}

/// Strict-section validators keyed by the top-level key, shared by
/// `check` and `set` (the "never persist what the next boot would
/// reject" guarantee). The a2a token env resolves at boot; structural
/// validation keeps `${NAME}` tokens literal — the permissive resolver
/// hands back the raw token, so an unset variable is a boot problem,
/// not a schema error.
final _sectionValidators = <String, void Function(dynamic value, String label)>{
  'memory': (value, _) => MemoryConfig.fromYaml(value),
  'cube': (value, _) => CubeSettings.fromYaml(value),
  'mcp': (value, _) => McpConfig.fromYaml(value),
  'redact': (value, _) => validateRedactSection(value),
  // The spills section (issue #678) parses tolerantly by design —
  // unknown keys and mistyped scalars become notes on the config, never
  // schema errors — so the validator never throws.
  'spills': (value, _) => SpillsConfig.fromYaml(value),
  // The sessions section (gh-1746) parses tolerantly like spills —
  // unknown keys and mistyped scalars become notes, never boot failures.
  'sessions': (value, _) => SessionsConfig.fromYaml(value),
  // Same rule for the projectContext section (issue #1761).
  'projectContext': (value, _) => ProjectContextConfig.fromYaml(value),
  'tools': (value, _) => ToolsConfig.fromYaml(value),
  // The links section (issue #691): strict on shape (a bad value throws,
  // nothing persists), tolerant on unknown keys (notes, never errors).
  'links': (value, _) => LinksConfig.fromYaml(value),
  'compaction': (value, label) {
    CompactionEngine.fromSection(value, label: label);
    // gh-2098: the trigger tuning keys validate with the SAME strict
    // parser the boot uses — a bad ratio/reserve must throw at `set`,
    // never persist what the next boot rejects.
    CompactionTuning.fromSection(value, label: label);
  },
  'models': (value, _) => ModelsConfig.fromYaml(value),
  'customProviders': (value, _) => _validateCustomProviders(value),
  'ttsr': (value, label) => TtsrConfig.fromYaml(value, sourcePath: label),
  'images': (value, _) => _validateImagesSection(value),
  'a2a': (value, _) => A2aConfig.fromYaml(value, (name) => '\${$name}'),
  'fabric': (value, _) => FabricConfig.fromYaml(value),
  'providerTimeouts': (value, _) => validateProviderTimeoutsSection(value),
  'agent': (value, _) => validateAgentSection(value),
  'voice': (value, label) => _validateVoiceSection(value, label),
  'skills': (value, _) => _validateSkillsSection(value),
  // The power section (sleep prevention, issue #325) delegates to the
  // SAME public strict parser CliConfig.fromYaml uses — no mirror to
  // keep in sync, unlike the private-parser sections above.
  'power': (value, _) => parsePowerSection(value),
  // The subagents section (background-subagent heartbeat, issue #383)
  // delegates to the SAME public strict parser CliConfig.fromYaml uses —
  // no mirror to keep in sync.
  'subagents': (value, _) => SubagentsConfig.fromYaml(value),
  // Deep validation (strict prompt names) lives behind cli_config.dart's
  // strict parser; here the section must be a string-valued map.
  'prompts': (value, _) => _validateStringMap(value, 'prompts'),
  // Issue #279: `tui.theme` must be a non-empty string (the theme itself
  // resolves at boot, where the user-theme set is known; unknown names
  // warn and keep the default).
  //
  // gh-1636 rework: the whole tui section delegates to the SAME public
  // strict parser CliConfig.fromYaml uses (`parseTuiSection`) — the
  // private mirror drifted twice (`classic` was missing, then
  // `statusLine`), rejecting legitimate boot-accepted configs from
  // `fa config check`/`set`. The parser is pure Dart (no `dart:io`),
  // like the `power:`/`output:` delegations above.
  'tui': (value, _) => parseTuiSection(value),
  // The output section (gh-1198) delegates to the SAME pure strict
  // parser CliConfig.fromYaml uses — no mirror to keep in sync.
  'output': (value, _) => parseOutputSection(value),
  // The self-update policy (issue #1377) mirrors cli_config.dart's strict
  // scalar parser (no import — dart:io); pinned to it by unit test.
  'auto_update': (value, _) => validateAutoUpdateScalar(value),
};

/// The `auto_update` scalar validator (issue #1377): `true`, `false` or
/// the `"notify"` string are legal; anything else throws — the same rule
/// `CliConfig.fromYaml` applies at boot (`autoUpdateModeFromYaml`, which
/// this file cannot import — it uses `dart:io`). Pinned to it by unit
/// test (the `pins against cli_config.dart` group).
void validateAutoUpdateScalar(Object? value) {
  // The yaml package hands back plain scalars (older versions wrap them
  // in YamlScalar) — accept both, like the `_scalarKeys` branch above.
  final scalar = value is YamlScalar ? value.value : value;
  if (scalar is bool || scalar == 'notify' || scalar == null) return;
  throw ConfigException(
    '"auto_update" must be true, false, or "notify", got: $scalar',
  );
}

void _validateCustomProviders(Object? node) {
  if (node is! YamlList) {
    throw ConfigException('must be a list of provider entries');
  }
  for (final entry in node) {
    CustomProviderEntry.fromYaml(entry);
  }
}

/// The strict `providerTimeouts:` section validator (mirrors the public
/// parser `parseProviderTimeouts` in `cli_config.dart`; pinned by test).
/// Shared by `check`, `set` and the settings flow (issue #393).
void validateProviderTimeoutsSection(Object? node) {
  if (node is! YamlMap) {
    throw ConfigException('must be a map, got: $node');
  }
  for (final entry in node.entries) {
    final key = '${entry.key}';
    if (key != 'connectTimeoutMs' && key != 'streamIdleTimeoutMs') {
      throw ConfigException('unknown "providerTimeouts" key: $key');
    }
    final value = entry.value;
    if (value is! int || value <= 0) {
      throw ConfigException(
        '"providerTimeouts.$key" must be a positive integer (milliseconds)',
      );
    }
  }
}

/// The strict `agent:` section validator, shared by `check`, `set` and
/// the settings flow (issues #394/#680). Mirrors the private boot parser
/// in `cli_config.dart` (pinned by test): the section takes exactly
/// `contextWindowCap` (a positive integer at or above the compaction
/// reserve — a cap below 16384 must never soften that floor; a cap above
/// the catalog window is the #729 raise path and validates unchanged),
/// `mode` (the load preset `default|pi|omp`, validated by the shared
/// [agentLoadModeValidationError] rule), `misuseBreaker` (a boolean —
/// gh-1572 makes the emitter render the kill switch, so the mirror has
/// to accept it or `fa config check` false-fails on fa's own output),
/// `identicalCallExemptTools` (a list of tool-name strings — the
/// gh-2461 loop-guard opt-out the abort text names; the boot parser in
/// `cli_config.dart` applies the same strict rule BY VALUE),
/// `stuckTool` (validated with the section's own strict parser, the same
/// one the boot parser applies) and the issue-#1786 foreground-budget
/// leaves (`foregroundCallBudgetSeconds`, `foregroundCallAutoConvert` —
/// each validated through [ForegroundCallBudgetConfig.fromLeaves], the
/// same strict parser the boot parser applies).
///
/// The per-key checks live in [_agentKeyValidators] — the same
/// table-driven shape the section dispatch above uses — so the dispatch
/// function itself stays flat (the gh-1572 rework's two new keys pushed
/// the switch form over the repo's CRAP ratchet; the table cannot drift
/// the same way a switch can).
void validateAgentSection(Object? node) {
  if (node is! YamlMap) {
    throw ConfigException('must be a map, got: $node');
  }
  for (final entry in node.entries) {
    final validate = _agentKeyValidators['${entry.key}'];
    if (validate == null) {
      throw ConfigException('unknown "agent" key: ${entry.key}');
    }
    validate(entry.value);
  }
}

/// The `agent:` per-key validators, keyed by the yaml key (gh-1572
/// rework). Note `config_service.dart` deliberately cannot import
/// `cli_config.dart` (dart:io lives in lib, the validator set must not) —
/// each entry mirrors the boot parser's rule BY VALUE, and the
/// emitter↔validator parity test in `config_service_test.dart` keeps the
/// mirror honest.
final _agentKeyValidators = <String, void Function(Object?)>{
  'contextWindowCap': _validateAgentCapValue,
  'misuseBreaker': _validateAgentMisuseBreakerValue,
  'identicalCallExemptTools': _validateAgentIdenticalCallExemptToolsValue,
  'stuckTool': (value) => StuckToolConfig.fromYaml(value),
  'foregroundCallBudgetSeconds': (value) =>
      ForegroundCallBudgetConfig.fromLeaves(budgetSeconds: value),
  'foregroundCallAutoConvert': (value) =>
      ForegroundCallBudgetConfig.fromLeaves(autoConvert: value),
  'mode': _validateAgentModeValue,
};

/// Mirrors `_parseAgentContextWindowCap` (the cap branch): a positive
/// integer at or above the compaction reserve — a cap below 16384 must
/// never soften that floor.
void _validateAgentCapValue(Object? value) {
  if (value is! int || value <= 0) {
    throw ConfigException(
      '"agent.contextWindowCap" must be a positive integer (tokens)',
    );
  }
  if (value < 16384) {
    throw ConfigException(
      '"agent.contextWindowCap" must be at least 16384 — below the '
      'compaction reserve the compaction trigger threshold would go '
      'negative',
    );
  }
}

/// Mirrors `_parseAgentMisuseBreakerValue` (gh-1572): a boolean, `false`
/// persisted, the `true` default never written.
void _validateAgentMisuseBreakerValue(Object? value) {
  if (value is! bool) {
    throw ConfigException('"agent.misuseBreaker" must be a boolean');
  }
}

/// Mirrors `_parseAgentIdenticalCallExemptToolsValue` (gh-2465 rework): a
/// list of tool-name strings — the gh-2461 loop-guard opt-out.
void _validateAgentIdenticalCallExemptToolsValue(Object? value) {
  if (value is! YamlList) {
    throw ConfigException(
      '"agent.identicalCallExemptTools" must be a list of tool names',
    );
  }
  for (final entry in value) {
    if (entry is! String) {
      throw ConfigException(
        '"agent.identicalCallExemptTools" entries must be tool-name '
        'strings (got: $entry)',
      );
    }
  }
}

/// Mirrors the boot parser's mode branch (issue #680): the shared
/// [agentLoadModeValidationError] rule — the same one the boot parser in
/// `cli_config.dart` applies, one source, no drift. `default` is legal
/// and explicit — the written file stays parseable.
void _validateAgentModeValue(Object? value) {
  final error = agentLoadModeValidationError(value);
  if (error != null) throw ConfigException(error);
}

/// Mirrors the strict private parser in `cli_config.dart` (pinned by
/// test).
void _validateImagesSection(Object? node) {
  if (node is! YamlMap) {
    throw ConfigException('must be a map, got: $node');
  }
  for (final entry in node.entries) {
    _validateImagesEntry('${entry.key}', entry.value);
  }
}

/// One `images:` key's value against its schema (gh-1713 split).
void _validateImagesEntry(String key, Object? value) {
  switch (key) {
    case 'registry':
      if (value is! bool) {
        throw ConfigException('"images.registry" must be a boolean');
      }
    case 'maxPerRequest':
      _validateImagesPositiveInt('"images.maxPerRequest"', value);
    case 'maxBytesPerRequest':
      _validateImagesPositiveInt('"images.maxBytesPerRequest"', value);
    case 'perModel':
      _validateImagesPerModel(value);
    case 'autoInspect':
      if (value is! bool) {
        throw ConfigException('"images.autoInspect" must be a boolean');
      }
    default:
      throw ConfigException('unknown "images" key: $key');
  }
}

/// A strict positive-int check; [what] names the key in the error.
void _validateImagesPositiveInt(String what, Object? value) {
  if (value is! int || value <= 0) {
    throw ConfigException('$what must be a positive integer');
  }
}

void _validateImagesPerModel(Object? value) {
  if (value is! YamlMap) {
    throw ConfigException(
      '"images.perModel" must be a map of model id → cap, got: $value',
    );
  }
  for (final model in value.entries) {
    _validateImagesPositiveInt('"images.perModel.${model.key}"', model.value);
  }
}

/// Mirrors the strict private parser in `cli_config.dart` (pinned by test).
void _validateSkillsSection(Object? node) {
  if (node is! YamlMap) {
    throw ConfigException('must be a map, got: $node');
  }
  for (final entry in node.entries) {
    switch ('${entry.key}') {
      case 'access':
        final value = '${entry.value}'.trim();
        if (!{'ask', 'granted', 'denied'}.contains(value)) {
          throw ConfigException(
            'skills.access must be ask, granted or denied, got: $value',
          );
        }
      case 'disableShellExecution':
        if (entry.value is! bool) {
          throw ConfigException(
            'skills.disableShellExecution must be a boolean',
          );
        }
      default:
        // A per-skill on/off toggle (issue #1151): any non-reserved key is
        // a skill name; the value must be on/off or a boolean.
        skillToggleValue('${entry.key}', entry.value);
    }
  }
}

void _validateStringMap(Object? node, String section) {
  if (node is! YamlMap) {
    throw ConfigException('$section must be a map');
  }
  for (final entry in node.entries) {
    if (entry.value is! String) {
      throw ConfigException('$section.${entry.key} must be a string');
    }
  }
}

/// Strict `voice:` section validator for `fa config check` / `set`: a map
/// with an optional integer `contextWindowCap` >= 16384 (tokens).
void _validateVoiceSection(dynamic value, String label) {
  if (value == null) return;
  if (value is! Map) {
    throw ConfigException('$label: voice section must be a map');
  }
  final cap = value['contextWindowCap'];
  if (cap == null) return;
  if (cap is! int || cap < 16384) {
    throw ConfigException(
      '$label.contextWindowCap must be an integer >= 16384 (tokens)',
    );
  }
}
