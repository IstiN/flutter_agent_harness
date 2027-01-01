import 'package:meta/meta.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:http/http.dart' as http; // the auto-update probe client
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_agent_harness/io.dart';
import 'package:flutter_agent_harness/src/cli/ansi_markdown.dart';
import 'package:flutter_agent_harness/src/cli/boot_update.dart';
import 'package:flutter_agent_harness/src/cli/ext_cli.dart';
import 'package:flutter_agent_harness/src/cli/jsr_cli.dart';
import 'package:flutter_agent_harness/src/cli/session_tree.dart';
import 'package:flutter_agent_harness/src/cli/session_archive_command.dart';
import 'package:flutter_agent_harness/src/cli/session_repair_command.dart';
import 'package:flutter_agent_harness/src/cli/session_slim_command.dart';
import 'package:flutter_agent_harness/src/cli/session_clean_command.dart';
import 'package:flutter_agent_harness/src/cli/tui_key_hints.dart';
import 'package:flutter_agent_harness/src/hub/dap_secret_redaction.dart';
// The ONLY place the core CLI imports the hub client package: downstream
// forks that want a different or no hub client patch this import and the
// 'hub' case in `builtInPlugin`.
import 'package:fa_hub_client/fa_hub_client.dart'
    show
        HubConfig,
        HubPlugin,
        defaultDapConfigFile,
        envClientSecret,
        envMasterSecret,
        persistDapConfig,
        readDapConfig,
        resolveDapSettings;
import 'fah_dap_command.dart';
import 'fah_hub_plugin.dart';
import 'fah_hub_serve.dart';
import 'package:flutter_agent_harness/src/hub/hub_boot_credential.dart';
import 'self_manage.dart';
import 'serve_bridge.dart';
import 'fah_boot_restore.dart';
import 'fah_herdr_spawn.dart';
import 'package:flutter_agent_harness/src/cli/provider_export.dart';
import 'fah_util.dart';
import 'fah_io.dart';
import 'fah_import.dart';
import 'fah_trajectory.dart';
import 'fah_network.dart';
import 'fah_connector.dart';
import 'fah_model.dart';
import 'fah_wire_host.dart';

/// Internal: shared across the fah facade files.
@internal
Future<void> runApp(List<String> args) async {
  final packageVersion = fahPackageVersion();
  // The Copilot PAT-mode user-agent carries the real fa version + OS
  // (`copilot/<version> (<os>) term/unknown`) — lib/ stays pure Dart, so
  // the host installs the identity at startup.
  installCopilotCliIdentity(
    version: packageVersion,
    os: Platform.operatingSystem,
  );
  applyProviderFilterEnv();
  applyCodeMieClientEnv();
  // Platform-aware chord display (issue #809): Option/Cmd labels on macOS.
  tuiKeyHintDarwin = Platform.isMacOS;
  // Device-network management has no model/provider dependency. Intercept
  // before prompt/provider resolution so headless login needs only its JWT.
  if (args.isNotEmpty && args.first == 'network') {
    exit(await runNetworkCommand(args.sublist(1)));
  }
  // `fa serve [--a2a|--bridge] [--port N] [--token T]` — the parser does
  // not know the serve forms, so they are intercepted before CliArgs
  // parsing: serve-specific flags are stripped from the parsed args and
  // kept for the late interception below (after model/key resolution).
  final serve = splitServeA2aArgs(args);
  // `fa wire-serve [--port N] [--stdio] [--token T]` (issue #1103) — the
  // headless AWP server. Intercepted like serve: the parser does not know
  // the form, and the words must never reach prompt parsing. Flag errors
  // (--stdio with --port, a bad --port) are LOUD startup failures (E2) —
  // never a silent fallback to another mode.
  final WireServeArgs wireServe;
  try {
    wireServe = splitWireServeArgs(args);
  } on FormatException catch (error) {
    fail(
      'usage: fa wire-serve [--port N] [--stdio] [--token T]\n'
      '${error.message}',
    );
  }
  // `fa hub serve [--port N]` — a local DAP hub, no agent boot
  // (docs/dap.md §8.1). Intercepted on the raw args BEFORE the serve
  // marker check below (`hub serve` contains the word "serve" but is a
  // different command): the words must never reach prompt parsing.
  if (args.isNotEmpty && args.first == 'hub') {
    exit(await runHubCommand(args.sublist(1)));
  }
  // `fa dap start|stop|status [--port N]` — the one-step local DAP hub
  // (issue #304): probe/spawn/enroll/stop with no agent boot, same raw-
  // args interception as `fa hub serve`.
  if (args.isNotEmpty && args.first == 'dap') {
    exit(await runDapCommand(args.sublist(1)));
  }
  // `fa connector run|status|stop [--port N]` — single-per-machine Machine
  // Connector daemon (docs/fa_network_connector.md §3 / §10).
  if (args.isNotEmpty && args.first == 'connector') {
    exit(await runConnectorCommand(args.sublist(1)));
  }
  final serveMarkerCount =
      (serve.serveA2a ? 1 : 0) + (serve.serveBridge ? 1 : 0);
  if (serveMarkerCount != 1 && args.contains('serve')) {
    fail(
      'usage: fa serve --a2a [--port N] [--token T] | '
      'fa serve --bridge [--port N] [--token T]',
    );
  }

  late final CliArgs parsed;
  try {
    parsed = switch (parseCliArgs(
      wireServe.wireServe ? wireServe.cliArgs : serve.cliArgs,
    )) {
      CliArgsHelp() => exitWithUsage(packageVersion),
      CliArgsVersion(:final output) => exitWithVersion(
        packageVersion,
        output: output,
      ),
      final CliArgs cliArgs => cliArgs,
    };
  } on CliArgsException catch (error) {
    stderr.writeln('fa: ${error.message}');
    stderr.writeln('Run with --help for usage.');
    // GOAL exit table (issue #1562): `fa import` usage errors exit 1, not
    // the EX_USAGE 64 the rest of the CLI uses.
    exit(args.isNotEmpty && args.first == 'import' ? 1 : 64);
  }

  // gh-1556: the ONE session deadline clock. The host env seeds it
  // (missing/invalid = feature off, silent); `--timer`/`--deadline`
  // override the env (later wins); `/timer` adjusts it live. An invalid
  // FLAG spec is the user's own words — a usage error, never a silently
  // wrong clock.
  final SessionDeadline sessionDeadline;
  try {
    sessionDeadline = resolveSessionDeadline(
      envValue: Platform.environment[deadlineEpochMsEnvVar],
      flagSpec: parsed.timer ?? parsed.deadline,
    );
  } on FormatException catch (error) {
    // Not dead code: parseCliArgs's `_validateDeadlineFlag` only checks
    // the spec's SHAPE — a well-formed but PAST epoch (e.g.
    // `--deadline 1893456000000`) passes there and throws here, at
    // `SessionDeadline.setEpochMs`. Keep this catch; it defends that one
    // narrow path.
    fail('invalid --timer/--deadline: ${error.message}');
  }

  // Quick self-management commands, intercepted before prompt resolution:
  // `fa update` swaps in the latest release binary; `fa uninstall` removes
  // the binary + PATH entry (and ~/.fah on a second confirmation).
  if (parsed.positionals.length == 1 && parsed.prompt == null) {
    switch (parsed.positionals.single) {
      case 'update':
        exit(await runSelfUpdate(currentVersion: packageVersion));
      case 'uninstall':
        exit(await runSelfUninstall());
    }
  }
  // `fa trajectory <verb> [sessionId] [--json] [--at N]` — read-only
  // trajectory views over a stored session; intercepted before prompt
  // resolution so the verb words never become a prompt.
  final trajectory = parsed.trajectory;
  if (trajectory != null) {
    exit(await runTrajectoryCommand(trajectory, parsed));
  }

  // `fa import --harness=... --all|--session=x` — cross-harness session
  // import (issue #1562), intercepted like trajectory: no agent boot and
  // ZERO provider/model/key wiring — imported content can never trigger a
  // model call during import (GOAL F8).
  final importCommand = parsed.importCmd;
  if (importCommand != null) {
    exit(await runImportCommand(importCommand, parsed));
  }

  // `fa ext <verb> ...` — headless JS extension management, intercepted
  // like trajectory: no agent boot, the exit code propagates.
  final ext = parsed.ext;
  if (ext != null) {
    final extEnv = LocalExecutionEnv(cwd: parsed.cwd ?? Directory.current.path);
    exit(
      await runExtCliCommand(
        ext,
        io: TerminalCliIO(headless: true),
        env: extEnv,
        projectDir: extEnv.cwd,
        userDir: homeDir(),
      ),
    );
  }

  // `fa jsr widget:test|widget:screenshot …` — the js_widget_runtime agent
  // CLI pass-through (gh-1033), intercepted like trajectory: no agent
  // boot. The child's stdout/stderr stream straight through and its exit
  // code propagates (CI-usable); platform bits (PATH) come from the
  // process, the only dart:io layer here.
  final jsr = parsed.jsr;
  if (jsr != null) {
    final jsrEnv = LocalExecutionEnv(cwd: parsed.cwd ?? Directory.current.path);
    exit(
      await runJsrCliCommand(
        jsr,
        io: SinkJsrCliIo(
          onStdout: stdout.write,
          onStderr: stderr.write,
          onNote: stderr.writeln,
        ),
        env: jsrEnv,
        projectDir: jsrEnv.cwd,
        pathEnv: Platform.environment['PATH'] ?? '',
        pathListSeparator: Platform.isWindows ? ';' : ':',
        windowsQuoting: Platform.isWindows,
      ),
    );
  }
  // `fa session list [--json] [--flat]` (issue #198) — the tree-grouped
  // session listing, intercepted like trajectory: no agent boot.
  // `fa session repair <sessionId|path> [--dry-run]` (gh-1073) — ledger
  // surgery on a bloated session file, also without booting the agent.
  final sessionList = parsed.sessionList;
  if (sessionList != null) {
    final io = TerminalCliIO(headless: true);
    final listEnv = LocalExecutionEnv(
      cwd: parsed.cwd ?? Directory.current.path,
    );
    final sessionRoot = parsed.sessionRoot ?? defaultSessionRoot();
    // One presence store shared by the repair and clean verbs (gh-1746
    // review: the wiring must not drift between the branches).
    final sessionPresenceStore = FileSessionPresenceStore(
      env: listEnv,
      root: sessionRoot,
      // gh-1660: the sweep deletes a stale presence file only when the
      // pid probe pronounces its process dead (or past the cleanup grace
      // without a pid) — wire the POSIX probe so live-but-stale rows are
      // never swept under a listing run.
      pidAlive: probePidAlive,
    );
    // The user's `sessions.retention` policy (gh-1746), read once for
    // both verbs: the clean verb enforces it, the list verb prints the
    // usage footer under a cap (Visibility; REG-1: absent = no footer).
    SessionRetentionConfig readRetention() {
      final cleanHome = homeDirectory();
      if (cleanHome == null || cleanHome.isEmpty) {
        return const SessionRetentionConfig();
      }
      try {
        return loadCliConfig(cleanHome).sessions?.retention ??
            const SessionRetentionConfig();
      } on ConfigException catch (error) {
        fail('invalid ~/.fah/config.yaml: ${error.message}');
      }
    }

    if (sessionList.verb == 'repair') {
      exit(
        await runSessionRepairCliCommand(
          write: io.write,
          writeln: io.writeln,
          env: listEnv,
          sessionRoot: sessionRoot,
          sessionId: sessionList.repairTarget,
          dryRun: sessionList.dryRun,
          presenceStore: sessionPresenceStore,
        ),
      );
    }
    if (sessionList.verb == 'slim') {
      // Issue #2509: `fa session slim <sessionId|path> [--dry-run]` —
      // externalize a legacy ledger's inline base64 images into the
      // registry beside the file, original kept at `<path>.bak`.
      exit(
        await runSessionSlimCliCommand(
          write: io.write,
          writeln: io.writeln,
          env: listEnv,
          sessionRoot: sessionRoot,
          sessionId: sessionList.repairTarget,
          dryRun: sessionList.dryRun,
          presenceStore: sessionPresenceStore,
        ),
      );
    }
    if (sessionList.verb == 'info') {
      // issue #1882 AC5: the size/records breakdown over one streaming
      // pass. Progress rides stderr; SIGINT cancels into a partial
      // report (exit 130) instead of a silent hang.
      exit(
        await runSessionInfoVerb(
          io: io,
          env: listEnv,
          sessionRoot: sessionRoot,
          command: sessionList,
        ),
      );
    }
    if (sessionList.verb == 'clean') {
      // gh-1746 AC6: `fa session clean [--dry-run]` — one retention sweep
      // pass, intercepted like repair: no agent boot. The policy comes
      // from the user config (`sessions.retention`, tolerant parse).
      // Reuses the enclosing io/env/root + the shared presence store so
      // the verbs cannot drift (gh-1746 review).
      exit(
        await runSessionCleanCliCommand(
          write: io.write,
          writeln: io.writeln,
          env: listEnv,
          sessionRoot: sessionRoot,
          retention: readRetention(),
          dryRun: sessionList.dryRun,
          presenceStore: sessionPresenceStore,
        ),
      );
    }
    if (sessionList.verb == 'archive' || sessionList.verb == 'unarchive') {
      // gh-2864: `fa session archive|unarchive <name|id>` — append the
      // `session_archived` record, intercepted like repair: no agent
      // boot, metadata only.
      exit(
        await runSessionArchiveCliCommand(
          write: io.write,
          writeln: io.writeln,
          env: listEnv,
          sessionRoot: sessionRoot,
          target: sessionList.repairTarget!,
          archived: sessionList.verb == 'archive',
        ),
      );
    }
    exit(
      await runSessionListCliCommand(
        write: io.write,
        writeln: io.writeln,
        env: listEnv,
        sessionRoot: sessionRoot,
        cwd: listEnv.cwd,
        json: sessionList.json,
        flat: sessionList.flat,
        archived: sessionList.archived,
        retention: readRetention(),
      ),
    );
  }

  // JS extension bootstrap (.fa/bootstrap.yaml, project then user): every
  // normal start applies it idempotently before the REPL or headless run;
  // E15 soft-fail lines go to stderr. FA_EXT_BOOTSTRAP_STRICT=1 makes a
  // bootstrap failure fatal instead.
  try {
    await applyBootstrapIfPresent(
      io: TerminalCliIO(headless: parsed.isHeadless),
      env: LocalExecutionEnv(cwd: parsed.cwd ?? Directory.current.path),
      projectDir: parsed.cwd ?? Directory.current.path,
      userDir: homeDir(),
      strict: envTruthy('FA_EXT_BOOTSTRAP_STRICT'),
    );
  } on Object catch (error) {
    fail('ext bootstrap failed: $error');
  }

  // Headless prompt resolution: --prompt-file read as UTF-8 verbatim
  // (missing/unreadable = usage error); -p verbatim; a first positional
  // naming an existing file inlines text files (.md/.markdown/.txt) or
  // attaches other files as a path reference; anything else is plain
  // prompt text.
  final String? headlessPrompt;
  try {
    headlessPrompt = resolveHeadlessPrompt(
      prompt: parsed.prompt,
      promptFile: parsed.promptFile,
      positionals: parsed.positionals,
    );
  } on CliArgsException catch (error) {
    fail(error.message);
  }

  // `fa config check|path|get|set` runs BEFORE loadCliConfig: check must
  // be able to diagnose exactly the broken config that would abort boot
  // (issue #29). homeDir may be null — the service reports the global
  // scope honestly.
  final earlyConfigCmd = parsed.config;
  if (earlyConfigCmd != null && earlyConfigCmd.verb != 'export-providers') {
    exit(
      await runConfigServiceCommand(
        earlyConfigCmd,
        io: TerminalCliIO(headless: true),
        env: LocalExecutionEnv(cwd: Directory.current.path),
        homeDir: homeDirectory(),
        // gh-2582 AC3: the env channel participates in the provenance
        // surfaces (get/check).
        environment: Platform.environment,
      ),
    );
  }

  final home = homeDirectory();
  if (home == null || home.isEmpty) {
    fail('cannot resolve home directory; pass --session-root');
  }
  // gh-1572 rework: mutable — the onUserConfigFileChanged hook re-syncs
  // it after every sanctioned settings-hub write to ~/.fah/config.yaml,
  // so persistConfig's copyWith base never re-renders the boot values
  // over a newer sanctioned edit.
  late CliConfig saved;
  try {
    saved = loadCliConfig(home);
  } on ConfigException catch (error) {
    fail('invalid ~/.fah/config.yaml: ${error.message}');
  }
  // Provider watchdog overrides (`providerTimeouts:` section): process-wide,
  // read by the adapters' connect/idle watchdogs on every request. The
  // FA_PROVIDER_TIMEOUT_SECONDS env value folds in over the section
  // (issue #1036: non-streaming fetch bound; env wins for CI runners).
  try {
    providerTimeoutsOverride = applyProviderTimeoutEnvOverride(
      saved.providerTimeouts,
      Platform.environment['FA_PROVIDER_TIMEOUT_SECONDS'],
    );
  } on ConfigException catch (error) {
    fail(error.message);
  }
  // Per-provider+model capability overrides (`models.overrides`, gh-1426):
  // process-wide, consulted by every model build (roles chains, the legacy
  // single model, custom definitions) — the resolver's top layer.
  modelCapabilityOverrides = saved.models?.overrides;
  // Per-provider stall-recovery tuning (issue #1398): registry entries
  // declaring `connectTimeoutMs`/`streamIdleTimeoutMs` seed the tuning
  // table the watchdogs read per request URL. No entries → the table
  // stays empty and every watchdog keeps today's exact value.
  seedProviderTuning(
    customProviders: saved.customProviders,
    customModels: saved.models?.custom,
    roleRefs: [
      for (final chain
          in saved.modelRoles?.roles.values ?? const <List<ModelRef>>[])
        ...chain,
    ],
  );

  // Auto-update boot hook (issue #1377, `auto_update:` config): `off` is
  // zero network; `notify` runs one bounded check and prints a
  // once-per-process banner; `on` applies + restarts into the successor
  // BEFORE the session boots — applied → exit(0), the successor inherits
  // stdio + this argv and resumes the session through its own --session
  // flag. Help/version and the update/uninstall quick commands exited
  // above; serve/wire-daemon runs are skipped (a daemon must not restart
  // itself under connected clients), and `fa config export-providers`
  // (intercepted below) is not a session boot either.
  final autoUpdateNotify = AutoUpdateNotify();
  // The banner is best-effort: once the TUI owns the terminal a late
  // stderr line would garble a frame, so the probe drops it instead
  // (issue #1377 review r4).
  var autoUpdateTuiOwnsScreen = false;
  switch (bootUpdateAction(
    mode: saved.autoUpdate,
    serveOrDaemon:
        serve.serveA2a ||
        serve.serveBridge ||
        wireServe.wireServe ||
        parsed.config != null,
  )) {
    case BootUpdateAction.none:
      break;
    case BootUpdateAction.notifyCheck:
      // Background probe: the boot never waits on it — the banner prints
      // WHEN the answer lands (a dead endpoint just stays silent; the
      // 3 s bound keeps a hung socket from printing late into a live
      // TUI). stderr — the same pre-TUI boot-notice channel as the
      // config warnings above.
      unawaited(() async {
        // The probe OWNS its client: `.timeout` abandons the in-flight
        // request at the bound, and closing here (finally, always) is
        // what actually releases the socket — not the inner finally,
        // which only runs when the abandoned fetch itself settles.
        final probe = http.Client();
        try {
          final latest = await fetchLatestTag(
            client: probe,
          ).timeout(const Duration(seconds: 3), onTimeout: () => null);
          if (latest != null &&
              compareVersions(latest, packageVersion) > 0 &&
              !autoUpdateTuiOwnsScreen) {
            final banner = autoUpdateNotify.banner(latest);
            if (banner != null) stderr.writeln(banner);
          }
        } on Object catch (_) {
          // Best-effort probe: a hostile/unreachable network must be
          // INVISIBLE (no banner), never a crash (issue #1377 review r4).
        } finally {
          probe.close();
        }
      }());
    case BootUpdateAction.applyAndExit:
      final outcome = await applyUpdate(
        currentVersion: packageVersion,
        launchArgs: args,
      );
      switch (outcome) {
        case ApplyUpdateOutcome.applied:
          exit(0);
        case ApplyUpdateOutcome.upToDate:
          break;
        case ApplyUpdateOutcome.refusedDevRun:
          stderr.writeln('fa: auto update unavailable for source runs');
        case ApplyUpdateOutcome.unsupportedPlatform:
          break; // The engine swapped and printed the restart hint.
        case ApplyUpdateOutcome.convergenceGuard:
          stderr.writeln(
            'fa: auto update paused — the release is not resolving '
            'through this channel yet; continuing on v$packageVersion',
          );
        case _:
          // Never crash the boot: one warn, then continue on the current
          // binary (restartFailed keeps the already-swapped new binary).
          stderr.writeln(
            'fa: auto update failed (${outcome.name}) — '
            'continuing on v$packageVersion',
          );
      }
  }

  // Session image registry (`images:` section, issue #171): process-wide,
  // read inside the agent loop's request build. Default: on.
  imageRegistryConfig = saved.images ?? const ImageRegistryConfig();

  // `fa config export-providers` — needs the loaded config (saved
  // providers + key names); check|path|get|set already ran above.
  final configCmd = parsed.config;
  if (configCmd != null) {
    final exportKeys = SecureKeyCache(platformSecureKeyStore());
    await exportKeys.preload(secureKeyPreloadNames(saved, baseUrl: null));
    exit(
      await runProviderExportCommand(
        configCmd,
        io: TerminalCliIO(headless: true),
        env: LocalExecutionEnv(cwd: Directory.current.path),
        entries: saved.customProviders,
        secureRead: exportKeys.read,
      ),
    );
  }

  // `fa provider export <name> [--check]` (issue #1704) — same config +
  // keychain needs as export-providers; not a session boot either.
  final providerCmd = parsed.providerCmd;
  if (providerCmd != null) {
    final exportKeys = SecureKeyCache(platformSecureKeyStore());
    await exportKeys.preload(secureKeyPreloadNames(saved, baseUrl: null));
    exit(
      await runProviderCredentialExportCommand(
        providerCmd,
        io: TerminalCliIO(headless: true),
        entries: saved.customProviders,
        secureRead: exportKeys.read,
      ),
    );
  }

  late final EffectiveCliArgs cliStartup;
  try {
    cliStartup = resolveEffectiveCliArgs(
      parsed,
      saved,
      env: Platform.environment,
    );
  } on ConfigException catch (error) {
    fail(error.message);
  }
  final effective = cliStartup.args;
  var provider = cliStartup.provider;
  final faPreconfig = cliStartup.faPreconfig;

  // gh-760: a persisted provider id no version knows must never brick the
  // boot. The config is shared with surfaces the CLI does not control
  // (the app, the extension, older/newer versions); the bad value gets a
  // loud named warning here (value, file, fallback taken, likely version
  // skew) and the known fallback provider takes over. The config file is
  // NOT modified — warn, don't mutate.
  if (cliStartup.unknownSavedProvider case final unknown?) {
    stderr.writeln(
      'warning: unknown provider "$unknown" in $home/.fah/config.yaml - '
      'written by a newer app/CLI version? falling back to '
      '"$provider" (the config was not modified; run /provider or edit '
      'the file to switch)',
    );
  }
  // gh-760 (review): a persisted provider/baseUrl PAIR an endpoint-locked
  // kind cannot serve (codex pointed at a stale foreign endpoint by a
  // partial write) degrades like an unknown id - the key gate would
  // otherwise refuse the boot with self-contradictory guidance.
  if (cliStartup.incompatibleSavedEndpoint case final conflict?) {
    stderr.writeln(
      'warning: saved provider "$conflict" only works with its own '
      'default endpoint - the saved baseUrl "${effective.baseUrl}" in '
      '$home/.fah/config.yaml is not servable by it; falling back to '
      '"$provider" (the config was not modified; run /provider or edit '
      'the file to switch)',
    );
  }
  // gh-1624 (review r2): a `--model`/`--base-url` flag over a restored
  // binding can author an UNVERIFIED dialect mismatch (private/router
  // endpoint, foreign `vendor/` prefix) — the flag path says it on the
  // same channel as the restore warnings above, never silently.
  for (final warning in cliStartup.bindingWarnings) {
    stderr.writeln('warning: binding — $warning');
  }

  final cwd = effective.cwd ?? Directory.current.path;
  final sessionRoot = effective.sessionRoot ?? defaultSessionRoot();
  // The execution env shared by the CLI config (tools, session storage),
  // the presence store (live-session heartbeats) and the per-folder model
  // state IO. Mutable cwd: a resumed session re-points it (see _loadSession).
  // gh-2891: the boot-env scrub decorator composes at the root of the CLI
  // env chain (below SessionVars/Secrets wiring) so every bash-tool child
  // shell drops this process's own per-process boot vars (FA_LOG_FILE) —
  // a nested `fa` inside bash must never re-open the parent's trace.
  // The leaf scrub lives in LocalShell._environment; the decorator is the
  // chain-level seam carrying the parent's own boot values.
  final cliEnv = BootEnvScrubExecutionEnv(
    LocalExecutionEnv(cwd: cwd),
    parentBootEnv: FaBootEnvScrubber(
      caseInsensitive: Platform.isWindows,
    ).ambientValues(Platform.environment),
    caseInsensitive: Platform.isWindows,
  );

  // Per-folder model memory: restore the model/provider triple last used
  // in THIS folder — a `/model` switch in another workspace must not leak
  // in across restarts. Explicit per-launch declarations win: --model,
  // --provider, --base-url, or an FA_PROVIDER_* env preconfig.
  final folderState = await loadFolderModelState(
    cliEnv,
    sessionsRoot: sessionRoot,
    cwd: cwd,
  );
  final applyFolderState =
      folderState != null &&
      folderModelStateApplies(
        modelExplicit: parsed.model != null,
        providerExplicit: parsed.providerExplicit,
        baseUrlExplicit: parsed.baseUrl != null,
        hasProviderPreconfig: faPreconfig != null,
      );
  // gh-760: the folder state is written by the same shared-config family
  // — validate its provider kind the same way. An unrecognizable kind
  // gets a named warning and the state file is ignored (never a boot
  // throw); every catalog name/kind resolves by construction. The restore
  // takes the RESOLVED spec's KIND (review): a state file carrying a
  // catalog name must not leak the raw name into the stream factory.
  final folderSpec = applyFolderState
      ? resolveCliProviderSpec(folderState.providerKind)
      : null;
  final state = folderState;
  // gh-760 (review): the same provider/baseUrl PAIR judgement as the saved
  // config restore — an endpoint-locked kind over a foreign state baseUrl
  // is not servable; the state file is ignored with a named warning.
  final folderEndpointConflict =
      state != null &&
      folderSpec != null &&
      folderSpec.endpointLocked &&
      state.baseUrl != null &&
      state.baseUrl != folderSpec.defaultBaseUrl;
  final folderStateUsable =
      applyFolderState && folderSpec != null && !folderEndpointConflict;
  if (state != null && applyFolderState && !folderStateUsable) {
    stderr.writeln(
      folderEndpointConflict
          ? 'warning: saved folder model state pairs '
                '"${state.providerKind}" with a foreign baseUrl '
                '"${state.baseUrl}" - the kind only works with its '
                'own default endpoint '
                '(${folderModelStatePath(sessionsRoot: sessionRoot, cwd: cwd)})'
                ' — ignoring it and keeping "$provider"'
          : 'warning: saved folder model state names unknown provider '
                '"${state.providerKind}" '
                '(${folderModelStatePath(sessionsRoot: sessionRoot, cwd: cwd)}) — '
                'ignoring it and keeping "$provider"',
    );
  }
  // gh-1000 (AC1): the state's saved-provider NAME pins WHICH saved entry
  // serves the restored model — two entries can share one endpoint and
  // modelId, and endpoint-keyed resolution would pick the first config
  // match (possibly the other account's key → 401). A name that no
  // longer resolves degrades to endpoint-keyed resolution with a note
  // (E1 — the model is kept). The resolution lives in fah_boot_restore.dart
  // (the pin logic's one testable home; round-3 review).
  final folderPinned = resolveBootFolderPin(
    state: folderStateUsable ? state : null,
    entries: saved.customProviders,
  );
  if (folderPinned.note != null) {
    stderr.writeln('note: ${folderPinned.note}');
  }
  final folderPinnedEntry = folderPinned.entry;
  final applyFolderModel = applyFolderState && folderStateUsable;
  if (applyFolderModel) {
    provider = folderSpec.kind;
  }
  final baseUrl = applyFolderModel ? folderState.baseUrl : effective.baseUrl;

  var model = applyFolderModel
      ? buildCliDefaultModel(
          provider,
          modelId: folderState.modelId,
          baseUrl: folderState.baseUrl,
          // A saved custom-provider entry carrying this endpoint's
          // authHeader (issue #964) must survive the restore.
          authHeader: authHeaderForBaseUrl(
            saved.customProviders,
            folderState.baseUrl,
          ),
          // Same for the CodeMie project (issue #1941): a boot restore
          // without the header bills the DEFAULT project — the pinned
          // entry's pick first, then the endpoint scan.
          projectHeader:
              folderPinnedEntry?.project ??
              projectHeaderForBaseUrl(
                saved.customProviders,
                folderState.baseUrl,
              ),
          thinkingLevel: faPreconfig?.thinkingLevel,
        )
      : buildModel(
          effective,
          input: faPreconfig?.input,
          thinkingLevel: faPreconfig?.thinkingLevel,
          // gh-1471 D4: a declared capability pair (bench's kimi mapping)
          // reaches the booted model; undeclared stays null — the catalog
          // layers decide, byte-identical to before.
          contextWindow: faPreconfig?.contextWindow,
          maxTokens: faPreconfig?.maxTokens,
        );

  // Initial cube (fa_cube Phase 1): --cube-config path > --cube name > the
  // project `.fah/config.yaml` `cube:` section > the saved user `cube:`
  // section (each config section only when enabled). A broken manifest is
  // a hard error — a requested cube must never fail open into an
  // unconfined run.
  String? cubeSource;
  CubeSpec? cubeSpec;
  try {
    cubeSource = resolveStartupCubeSource(
      flagConfigPath: parsed.cubeConfigPath,
      flagName: parsed.cubeName,
      project: loadProjectCubeSettings(cwd),
      user: saved.cube,
    );
    final isPath = cubeSource?.contains('/') ?? false;
    cubeSpec = await CubeResolver.resolve(
      env: cliEnv,
      path: isPath ? cubeSource : null,
      name: isPath ? null : cubeSource,
      homeDir: home,
    );
  } on ConfigException catch (error) {
    fail(error.message);
  }

  // Compaction engine (issue #148, default flip #287): `--compaction-engine`
  // flag > the project `.fah/config.yaml` `compaction:` section > the saved
  // user `compaction:` section > structured (2.0 default; classic is the
  // legacy rollback). Strict parse errors are hard startup errors (a typo
  // must never silently downgrade the engine).
  final compactionEngine = resolveCompactionEngine(
    session: effective.compactionEngine,
    project: loadProjectCompactionEngine(cwd),
    global: saved.compactionEngine,
  );

  // gh-241 follow-up #5b (parity with the app, owner live test): the
  // PROJECT `.fah/config.yaml` `agent.contextWindowCap` wins over the
  // saved user cap — through the loader the Flutter app already uses. The
  // CLI used to ignore it (dead config there: a tester's project `25000`
  // was silently dropped). Same validation as the user key: a strict
  // parse error is a hard startup error (reported, never a stack trace).
  ({int? cap, String? source}) contextWindowCap = (cap: null, source: null);
  try {
    contextWindowCap = resolveContextWindowCap(
      userCap: saved.contextWindowCap,
      projectCap: loadProjectContextWindowCap(cwd),
    );
  } on ConfigException catch (error) {
    fail(error.message);
  }

  // Judge budget knob (issue #541): user-level `compaction.
  // judgeBudgetSeconds`; `null` keeps the 90s default.
  final compactionJudgeBudgetSeconds = saved.compactionJudgeBudgetSeconds;

  // Compaction trigger tuning (gh-2098): the `compaction:` section's
  // `triggerRatio`/`reserveTokens`/`keepRecentTokens`, merged per key
  // (project `.fah/config.yaml` wins over user `~/.fah/config.yaml`).
  // gh-2582: the `FA_COMPACTION__*` env channel slots between the files
  // and the queue entry block — a bad value or an unknown variable is a
  // hard boot error naming the env var (AC2), and every set variable is
  // named in the boot diagnostics.
  final CompactionTuning? compactionTuning;
  try {
    compactionTuning = mergeCompactionTuning(
      global: saved.compactionTuning,
      env: compactionTuningEnvOverride(Platform.environment),
      project: loadProjectCompactionTuning(cwd),
    );
    for (final line in compactionEnvOverridesReport(Platform.environment)) {
      stderr.writeln('note: compaction tuning from env — $line');
    }
  } on ConfigException catch (error) {
    fail(error.message);
  }

  // Raw wire dumps (issue #385 F5): opt-in only — the project
  // `.fah/config.yaml` `trajectory:` section wins over the user one.
  // gh-1745: the same section carries the request-blob spill policy
  // (default ON; a project kill switch wins over the user default too).
  final trajectorySection = loadProjectTrajectorySection(cwd);
  final wireDump = trajectorySection?.wireDump ?? saved.wireDump;
  final trajectoryRequestBlobs =
      trajectorySection?.requestBlobs ?? saved.trajectoryRequestBlobs;
  final trajectoryRequestBlobMaxMb =
      trajectorySection?.requestBlobMaxMb ?? saved.trajectoryRequestBlobMaxMb;
  final trajectoryRequestBlobMaxBytes =
      trajectorySection?.requestBlobMaxBytes ??
      saved.trajectoryRequestBlobMaxBytes;
  final trajectoryRequestBlobTtlDays =
      trajectorySection?.requestBlobTtlDays ??
      saved.trajectoryRequestBlobTtlDays;

  // Remote provider catalog (fa1.dev/models-catalog.json): default model
  // ids and per-provider context-window tables for endpoints that don't
  // publish them. Preloaded once, non-blocking (a 10s timeout, never
  // throws) — pickers fall back to the live endpoint + local defaults.
  await remoteCatalogEnrichment.preload(client: sharedProviderHttpClient());

  // Provider queue (issue #418, gh-1781): FA_PROVIDERS_QUEUE env > project
  // .fah/config.yaml `providersQueue:` > user ~/.fah/config.yaml. A parse
  // error in a PRESENT scope is a hard startup error (line:col); no queue
  // set anywhere = zero change (byte-identical legacy boot). The winning
  // queue REPLACES the main-model resolution; the boot notes name the
  // winning scope and the shadowed scopes. Resolved BEFORE the secure-store
  // preload so the queue's key names join the preload set (I4), and before
  // the legacy key gate so an active queue satisfies it (I1).
  ProviderQueueResolution? queueResolution;
  try {
    final queue = resolveProviderQueueAtBoot(projectDir: cwd, homeDir: home);
    if (queue.entries.isNotEmpty) {
      // Queue entries may carry their own watchdog tuning (issue #1398);
      // they register by baseUrl like every other registry entry.
      seedProviderTuning(queueEntries: queue.entries);
      queueResolution = queue;
    }
  } on ConfigException catch (error) {
    fail(error.message);
  }
  // Platform secure storage (macOS Keychain / Secret Service / Windows
  // Credential Locker): backs up every provider key the environment does
  // not set. Reads are process spawns, so the store is preloaded once into
  // a synchronous session cache — every later lookup (startup resolution,
  // the banner, `/provider`, `/key`) hits the snapshot.
  //
  // gh-1059: the preload report feeds the boot diagnostics — every read
  // logged under --debug-secrets / FA_DEBUG_KEYS, and a config that
  // references store keys while NONE resolve prints a warning instead of
  // the silent keyless boot. gh-1781: the resolved boot queue's key names
  // join both sets (preload + the config-referenced diagnostics when the
  // winning queue comes from the project/user config).
  final keyCache = SecureKeyCache(platformSecureKeyStore());
  final keyPreloadReport = await keyCache.preload(
    secureKeyPreloadNames(
      saved,
      baseUrl: baseUrl,
      queueEntries: queueResolution?.entries ?? const [],
    ),
  );
  for (final line in secureKeyBootDiagnostics(
    report: keyPreloadReport,
    referencedKeyNames: referencedSecureKeyNames(
      saved,
      queueEntries:
          queueResolution != null &&
              queueResolution.scope != ProviderQueueScope.env
          ? queueResolution.entries
          : const [],
    ),
    debug:
        parsed.debugSecrets ||
        isTruthyEnvValue(Platform.environment['FA_DEBUG_KEYS']),
    storeLabel: keyCache.label,
  )) {
    stderr.writeln(line);
  }

  // gh-1570 incident REG: a key-slot derivation change must never strand
  // stored keys. Copy legacy cross-spelling slots onto the canonical slot
  // (non-destructive, keychain in scope) BEFORE any resolution runs, and
  // surface the per-move notices on stderr (never stdout — the headless
  // events channel rule).
  for (final line in await migrateLegacyKeySlots([
    for (final entry in saved.customProviders)
      (
        baseUrl: entry.baseUrl,
        providerName: entry.name,
        pinnedKeyName: entry.keyName,
      ),
    if (saved.modelRoles case final roles?)
      for (final chain in [
        ...roles.roles.values,
        for (final override in roles.pathOverrides) ...override.roles.values,
      ])
        for (final ref in chain)
          if (ref.baseUrl != null)
            (
              baseUrl: ref.baseUrl!,
              providerName: null,
              // An explicitly pinned ref migrates onto ITS slot (the pin
              // is the contract surface); unpinned refs onto the
              // endpoint's canonical slot.
              pinnedKeyName: ref.apiKeyName,
            ),
  ], keyCache)) {
    stderr.writeln(line);
  }

  // gh-1679: slots whose key never reached the durable store must not
  // masquerade as saved — the wizard's persisted `keyNotPersisted` marker
  // (plus any in-process save degradations) renders one boot line per
  // affected slot with the retry command, on stderr like every boot
  // diagnostic (never stdout — the headless events channel rule). AFTER
  // the legacy-slot migration above (gh-1679 review): the note decides
  // "slot still empty" via this snapshot, so a flagged entry whose key
  // just got copied onto its canonical slot must not get a "did not
  // reach the store" line one statement before the copy lands.
  for (final line in secureKeySaveDegradationLines(
    keys: keyCache,
    customProviders: saved.customProviders,
  )) {
    stderr.writeln(line);
  }

  // gh-1000 (E2): when the boot-pinned key slot exists in BOTH the
  // environment and the store with different values, note the provenance
  // order (the env value wins). Detection + wording are the shared
  // envShadowingNote rule (key_status.dart) — the restore note and the
  // banner hint use the same one.
  final pinnedKeyName = folderPinnedEntry?.keyName;
  if (pinnedKeyName != null) {
    final note = envShadowingNote(
      pinnedKeyName,
      Platform.environment[pinnedKeyName],
      keyCache.read(pinnedKeyName),
    );
    if (note != null) stderr.writeln('note: $note');
  }

  // Prompt overrides: the `prompts:` section of ~/.fah/config.yaml (file
  // paths resolve against the agent cwd, `~` expands; missing files are a
  // hard error, never a silent fallback).
  late final PromptOverrides promptOverrides;
  try {
    promptOverrides = resolvePromptOverrides(
      saved.promptOverrides,
      homeDir: home,
      baseDir: cwd,
    );
  } on ConfigException catch (error) {
    fail('invalid ~/.fah/config.yaml: ${error.message}');
  }

  // --system-prompt[-file]: a per-invocation system prompt override that
  // wins over the config prompts: section and the built-in mode prompts.
  // The flag file resolves like file-as-prompt: relative to the process
  // working directory, where the user typed the command.
  var flagSystemPrompt = parsed.systemPrompt;
  final systemPromptFile = parsed.systemPromptFile;
  if (systemPromptFile != null) {
    try {
      flagSystemPrompt = loadPromptFile(
        systemPromptFile,
        homeDir: home,
        baseDir: Directory.current.path,
        source: '--system-prompt-file',
      );
    } on ConfigException catch (error) {
      fail(error.message);
    }
  }

  // Model roles (optional): when ~/.fah/config.yaml declares a `roles:`
  // section, runs resolve through the default role's fallback chain with
  // key rotation. The legacy single provider/model path stays the fallback
  // when no default role resolves.
  final rolesConfig = saved.modelRoles;
  final roleSecrets = rolesConfig == null
      ? const <String, String>{}
      : collectRoleSecrets(
          rolesConfig,
          keyCache,
          customProviders: saved.customProviders,
        );
  ModelRolesResolver? rolesResolver;
  var defaultRoleResolved = false;
  // Issue #1552 AC4: the roles-drop warning additionally surfaces in the
  // TUI notice stream — stderr alone is invisible inside the alternate
  // screen. Non-null hands the line to the CLI, which prints it in line
  // mode and re-prints it after the TUI banner.
  String? rolesDropNotice;
  if (rolesConfig != null) {
    rolesResolver = ModelRolesResolver(
      config: rolesConfig,
      secrets: roleSecrets,
      // Issue #1552: chain entries may name `customProviders:` entries by
      // name (`provider: aiai`) — the resolver resolves them through the
      // registry exactly like the equivalent kind+baseUrl entry.
      customProviders: saved.customProviders,
      cwd: cwd,
      homeDir: home,
    );
    // FA_PROVIDER_* preconfig = one explicit provider switch for the whole
    // session: pin the default role to a single-entry chain on the env
    // provider — the same setDefaultChain + applyToAgent path a runtime
    // `/provider <name>` switch takes in roles mode. Roles the config
    // pins explicitly keep their chains; unpinned roles inherit the
    // default, so every resolution (default/smol/slow/plan) lands on the
    // env provider. A keyless declaration pins TOO (gh-1570 AC8/M8): a
    // localhost bench endpoint needs no key, and the bench must measure
    // the PRECONFIGURED provider — saved roles never outrank the env.
    if (faPreconfig case final preconfig?) {
      final keyVar = preconfig.apiKeyEnvVar;
      if (keyVar != null) rolesResolver.addSecret(keyVar, preconfig.apiKey);
      rolesResolver.setDefaultChain([
        ModelRef(
          provider: preconfig.spec.name,
          modelId: preconfig.modelId,
          baseUrl: preconfig.baseUrl,
          apiKeyName: keyVar,
          input: preconfig.input,
          thinkingLevel: preconfig.thinkingLevel,
          keyless: keyVar == null,
        ),
      ]);
    }
    try {
      defaultRoleResolved = rolesResolver.resolveRole(defaultModelRole) != null;
    } on UnusableRoleChainException catch (error) {
      // gh-760: degrade, never brick. The chain names providers NO version
      // knows (a config written by a newer app/CLI version) — gh-1570
      // (incident 2026-10-12) extended the SAME degrade to every
      // no-usable-entry shape: a chain of KNOWN providers merely missing
      // keys is RECOVERABLE (a `/key set` repairs it), and hard-exiting
      // the binary locks the user out of the repair tool itself. Warn on
      // stderr with the reasons (the skipped entries are named) and fall
      // back to the legacy single-model path. Unknown-provider entries
      // were already skipped with named reasons by the resolver; the
      // throw only fires when no usable entry remains. The drop is
      // whole-resolver BY DESIGN (gh-760 review): the per-turn main-model
      // path re-enters chainFor, so a half-alive resolver would move the
      // failure to mid-session; the aux roles ride guarded best-effort
      // paths either way.
      rolesDropNotice =
          'warning: model roles config is unusable (${error.message}) — '
          'falling back to the configured single provider/model';
      stderr.writeln(rolesDropNotice);
      rolesResolver = null;
      defaultRoleResolved = false;
    } on ConfigException catch (error) {
      // Any other ConfigException from the resolver is a CURRENT-version
      // misconfiguration that cannot be recovered in-session — keep the
      // loud boot failure. (The no-usable-entry shapes are all
      // UnusableRoleChainException now and degrade above.)
      fail('invalid model roles config: ${error.message}');
    }
    // gh-2602: a chain entry pairing a Copilot credential with a
    // non-copilot kind is served as copilot (the resolver self-heals) —
    // the boot names the role and the fix on stderr, and the CLI notice
    // channel re-prints it (printRolesDropNotice) where the user looks.
    final copilotChainWarning = rolesResolver?.copilotChainWarning;
    if (copilotChainWarning != null) {
      stderr.writeln(copilotChainWarning);
    }
  }
  // Provider queue runtime (gh-1781): built right after the roles resolver
  // and BEFORE the legacy key gate — an all-keyless queue fails here with
  // the loud queue error naming every skipped entry (I3, never the legacy
  // `missing API key: set OPENROUTER_API_KEY` shape), and the gate below
  // sees the active queue (`queueResolved`).
  ProviderQueueRuntime? queueRuntime;
  final queueNotices = <String>[];
  // gh-1624 (review r2): queue entries carrying an unverified dialect
  // mismatch say it on the boot — the queue lane replaces main-model
  // resolution, its warnings never ride silently.
  final queueBindingWarnings = <String>[];
  final queueSecrets = queueResolution == null
      ? const <String, String>{}
      : collectQueueSecrets(queueResolution.entries, keyCache);
  if (queueResolution != null) {
    try {
      queueRuntime = ProviderQueueRuntime.build(
        queueResolution,
        secrets: queueSecrets,
        onBindingWarning: queueBindingWarnings.add,
      );
      queueNotices.addAll(queueResolution.notices);
    } on ConfigException catch (error) {
      fail(error.message);
    }
  }
  late final String apiKey;
  try {
    // The FA_PROVIDER_* declaration carries its own key resolution (the
    // apiKeyEnvVar ref, or its _BASE64 twin): the env value IS the source
    // of truth for the booted session — store and config never override
    // it. Empty means a keyless endpoint (no ref declared — the spec's
    // env names are never probed).
    apiKey = faPreconfig != null
        ? faPreconfig.apiKey
        : startupApiKey(
            provider,
            keyCache,
            baseUrl: baseUrl,
            customProviders: saved.customProviders,
            defaultRoleResolved: defaultRoleResolved,
            interactive: headlessPrompt == null && !wireServe.wireServe,
            // The restored folder state's saved entry (gh-1000 AC1): its
            // own key slot resolves FIRST — the account the session
            // actually ran on, never a same-endpoint twin.
            pinnedKeyName: folderPinnedEntry?.keyName,
            // gh-1781: an active queue replaces the main-model resolution
            // — the legacy single-provider key is optional under it (I1).
            queueResolved: queueRuntime != null,
          );
  } on ConfigException catch (error) {
    fail(error.message);
  }

  // gh-1781 (I6): an active queue owns the boot model identity when the
  // launch pinned none of its own — no explicit --provider/--model/
  // --base-url flag, no FA_PROVIDER_* preconfig, no per-folder restore.
  // The capability boot notes and the AgentCliConfig then name the active
  // queue head instead of the unused CliConfig default; the provider kind
  // is the head's adapter kind.
  if (queueRuntime != null &&
      queueOwnsBootModel(
        modelFlag: parsed.model != null,
        providerFlag: parsed.providerExplicit,
        baseUrlFlag: parsed.baseUrl != null,
        hasProviderPreconfig: faPreconfig != null,
        folderRestoreApplied: applyFolderModel,
      )) {
    model = queueRuntime.streamFunction.currentModel;
    provider = resolveCliProviderSpec(model.provider)?.kind ?? provider;
  }
  // The per-provider tuning boot notes (issue #1398, review r2): captured
  // AFTER the queue pass above so queue-carried tuning entries are in the
  // table — the queue lane replaces main-model resolution, its entries
  // must print like every other lane's.
  final tuningNotices = providerTuningBootNotices();

  // Redact the API keys this CLI knows about from tool results and the
  // provider context, so they cannot leak into the LLM conversation or the
  // session files (assembled by [buildSecretRedactor]).
  // The layered redaction pipeline (issue #24): assembled from the
  // `redact:` config (null = defaults) BEFORE the secret redactor so the
  // redactor's dual registration feeds the pipeline's registered layer.
  final redactionPipeline = buildRedactionPipeline(effective.redact);
  // Automatic tool-result spilling (issue #678): the project
  // `.fah/config.yaml` `spills:` section wins wholesale over the user
  // one (same merge as the other project sections). Null = absent —
  // no spill hooks, byte-identical legacy boot.
  final spillsConfig = loadProjectSpillsConfig(cwd) ?? saved.spills;
  // The console log dial (issue #2117): flag > env > project
  // .fah/config.yaml `logging:` > user ~/.fah/config.yaml `logging:` >
  // the `warn` interactive default. An invalid level is a LOUD boot
  // failure, never a silent fallthrough. Headless stdout stays pinned:
  // the resolved level filters the interactive console only (headless
  // opts in solely via the flag/env — `consoleExplicit`).
  final ResolvedLogSettings loggingSettings;
  try {
    loggingSettings = resolveLogSettings(
      flagLevel: parsed.logLevel,
      envLevel: Platform.environment['FA_LOG_LEVEL'],
      project: loadProjectLoggingSection(cwd),
      user: saved.logging,
      debugKeys:
          parsed.debugSecrets ||
          isTruthyEnvValue(Platform.environment['FA_DEBUG_KEYS']),
    );
  } on ConfigException catch (error) {
    fail(error.message);
  }
  // The projectContext budget (issue #1761): user-level `projectContext:`
  // section only — a global resource knob, not a repo-traveling one.
  final projectContextConfig = saved.projectContext;
  final redactor = buildSecretRedactor(
    roleSecrets: roleSecrets,
    // gh-1781 (I5): every resolved queue credential (custom `apiKeyEnv`
    // names, rotation stacks, refresh tokens) joins the redaction before
    // any tool or stream executes.
    queueSecrets: queueSecrets,
    keys: keyCache,
    pipeline: redactionPipeline,
  );
  // The FA_PROVIDER_* key ref may name ANY env var (not one of the
  // well-known catalog names) — redact it under its own name so the ref'd
  // value can never reach the transcript. A keyless declaration (no ref)
  // carries no secret.
  if (faPreconfig case final preconfig? when preconfig.apiKey.isNotEmpty) {
    redactor.register(preconfig.apiKeyEnvVar!, preconfig.apiKey);
    redactionPipeline?.registerSecret(preconfig.apiKey);
  }
  // Whether the redactor is attached to the agent. A keyless startup leaves
  // it detached; a `/provider` token arriving at runtime attaches it then.
  var redactorAttached = !redactor.isEmpty;

  final webSearch = webSearchSecrets();

  late final Future<void> Function() persistConfig;

  // Media slots (gh-1984 AC5/AC8): ONE persisted source for every host —
  // the `models:` slots the app and `/models set` write. The explicit
  // flags stay the override; without one the persisted slot serves.
  // Resolution re-runs per image read via the resolver below, so a
  // `/models set` edit (or a key landing in the secure store) applies
  // without a restart.
  Future<String?> resolveMediaSlotKeyName(String name) async {
    final envValue = Platform.environment[name];
    if (envValue != null && envValue.isNotEmpty) return envValue;
    return keyCache.read(name);
  }

  // The live models config the slot resolvers read: ONE instance shared
  // with AgentCliConfig.modelsConfig below, which the `/models set` flow
  // mutates — on a config with no `models:` section the empty fallback is
  // the instance the commands mutate, so a mid-session slot edit reaches
  // the per-read resolvers (gh-1984 review thread 6).
  final liveModels = saved.models ?? ModelsConfig();

  // The LIVE main connection (gh-1984 review thread 10): the media
  // generation tools read `AgentCli._apiKey` / `state.model` per call, so
  // a mid-session `/provider` switch re-points the same-host main-key
  // reuse — the media read tools follow the same rule. Until the CLI is
  // constructed (the eager boot resolution below runs first) the
  // boot-resolved values serve; after, the accessors read the CLI live.
  AgentCli? mediaMainConnection;
  String liveMainBaseUrl() =>
      mediaMainConnection?.agent.state.model.baseUrl ?? model.baseUrl;
  String liveMainApiKey() => mediaMainConnection?.apiKey ?? apiKey;

  /// The effective vision capability: `--vision-model` (the override,
  /// hard-failing the boot without a key — unchanged) else the persisted
  /// `models.slots.vision`, read live with the main connection in scope
  /// (gh-184 same-host key reuse — review thread 2).
  Future<InspectImageConfig?> resolveVisionConfig() => cliVisionSlotResolver(
    flagModel: effective.visionModel,
    flagBaseUrl: effective.visionBaseUrl,
    modelsConfig: liveModels,
    resolveKey: resolveMediaSlotKeyName,
    // The main connection in scope = the LIVE model's endpoint (the same
    // accessor MediaToolServices rides: `state.model.baseUrl`) — a
    // `/models set vision <id>` slot with no apiKeyName on the SAME host
    // reuses the main key (gh-184; review thread 2), and a mid-session
    // `/provider` switch re-points the match (review thread 10).
    mainBaseUrl: liveMainBaseUrl,
    mainApiKey: liveMainApiKey,
    flagConfig: (modelId, flagBaseUrl) => InspectImageConfig(
      modelId: modelId,
      apiKey: resolveApiKey('vision', keyCache, fallback: liveMainApiKey()),
      baseUrl: flagBaseUrl,
    ),
  )();

  /// The effective transcription capability: `--transcribe-model` (the
  /// override, unchanged) else the persisted `models.slots.transcription`
  /// (same live + main-connection rules).
  Future<TranscribeAudioConfig?> resolveTranscribeConfig() =>
      cliTranscriptionSlotResolver(
        flagModel: effective.transcribeModel,
        flagBaseUrl: effective.transcribeBaseUrl,
        modelsConfig: liveModels,
        resolveKey: resolveMediaSlotKeyName,
        // The main connection in scope = the LIVE model's endpoint (the
        // same accessor MediaToolServices rides: `state.model.baseUrl`) —
        // a `/models set` slot with no apiKeyName on the SAME host reuses
        // the main key (gh-184; review thread 2), re-pointed live on a
        // `/provider` switch (review thread 10).
        mainBaseUrl: liveMainBaseUrl,
        mainApiKey: liveMainApiKey,
        flagConfig: (modelId, flagBaseUrl) => TranscribeAudioConfig(
          modelId: modelId,
          apiKey: resolveApiKey(
            'transcribe',
            keyCache,
            fallback: liveMainApiKey(),
          ),
          baseUrl: flagBaseUrl,
        ),
      )();

  final visionConfig = await resolveVisionConfig();
  final transcribeConfig = await resolveTranscribeConfig();

  // The process's single hub client instance: registered as the `hub`
  // plugin when enabled, and read by the settings-hub DAP / Hub flow's
  // snapshot seam below. Constructing it has no side effects — the client
  // connects only in `start()` (driven by the plugin host).
  // A MUTABLE copy of the process environment shared with the plugin
  // host: Platform.environment is read-only, but the interactive /dap
  // "Set master secret" flow enables DAP at runtime by writing into
  // this map (the hub plugin re-reads it on every access).
  final dapEnvironment = Map<String, String>.of(Platform.environment);
  // "The next boot is online by itself" (docs/dap.md): with no explicit
  // env credential, seed the hub kill-switch key from the persisted
  // `~/.dap/config.json` `clientSecret` (the explicit prior opt-in from
  // `/dap start`). Without this the hub plugin never connects on a fresh
  // boot and `agent_directory` shows file inboxes only — hub peers (the
  // browser extension, embedded hosts) stay invisible from the CLI.
  seedHubBootCredential(
    dapEnvironment,
    masterSecretKey: envMasterSecret,
    clientSecretKey: envClientSecret,
    dapConfig: readDapConfig(defaultDapConfigFile(null, dapEnvironment)),
  );
  final hubPlugin = HubPlugin(environment: dapEnvironment);
  // gh-1888 review (AC8/AC14): the DAP env contract carries secrets
  // (plaintext channel privs in DAP_CHANNELS_JSON, the hub credential,
  // the key passphrase) and every bash child inherits them — register
  // them with BOTH masking systems BEFORE any tool runs, exactly like
  // the API keys above. The hub plugin additionally hooks every
  // runtime-resolved secret (decrypted privs, auto-provisioned
  // passphrases) into the same registration.
  registerDapEnvSecrets(
    dapEnvironment,
    redactor: redactor,
    redactionPipeline: redactionPipeline,
  );
  final resolved = await resolvePlugins(
    effective,
    cliEnv,
    hubPlugin,
    dapEnvironment,
    // `fabric.hub: false` (issue #304 E6) — the legacy kill switch: no
    // hub primary in the messaging fabric, byte-identical directory.
    fabricHubAllowed: saved.fabric?.hub ?? true,
    secretRedactor: redactor,
    redactionPipeline: redactionPipeline,
  );

  Future<void> teardownPlugins() async {
    try {
      await resolved.hubHost?.dispose();
    } on Object {
      // Clean-shutdown hygiene must never replace the intended exit code.
    }
  }

  // Signal-driven headless exits live in fah_util.dart; give that seam
  // the same idempotent cleanup as the normal branch finally blocks.
  fahPluginTeardown = teardownPlugins;

  // gh-1895 review: every fail that runs AFTER plugin resolution must
  // remove the runtime plaintext-key overlay before the usage exit — the
  // next boot's guard sweep would reclaim it eventually, but the overlay
  // must not linger on disk for the whole gap.
  Future<Never> failAfterPlugins(String message) async {
    await teardownPlugins();
    fail(message);
  }

  if (!const {'code', 'architect', 'review'}.contains(effective.mode)) {
    await failAfterPlugins('unknown mode: ${effective.mode}');
  }
  final promptTemplateDirs = <String>[
    '$cwd/.fah/prompts',
    '$home/.fah/prompts',
    ...effective.promptTemplateDirs,
  ];

  final terminalIo = TerminalCliIO(headless: headlessPrompt != null);
  // wire-serve (issue #1103): the io is a SILENT sink — every rendered
  // line dies there, so nothing TUI-shaped can ever reach the protocol
  // stream (the one stdout line is the startup line, written by the
  // transport, outside the CLI). Diagnostics keep stderr via writeln.
  CliIO io = wireServe.wireServe ? WireServeSilentCliIO() : terminalIo;
  // --log-file (issue #91): tee the rendered session trace into a file so
  // a parent CLI's stdout capture cannot swallow it. The sink is a sync
  // RandomAccessFile — unbuffered, so `tail -f` streams the trace live and
  // even a SIGINT exit never loses the tail of the log. FA_LOG_FILE
  // (issue #178) is the env twin — the default when the flag is absent,
  // so CI hosts that cannot pass flags still leave the trace; flag wins.
  RandomAccessFile? logTeeFile;
  final logPath = parsed.logFile ?? logFileFromEnv(Platform.environment);
  if (logPath case final path?) {
    final RandomAccessFile tee;
    try {
      tee = File(path).openSync(mode: FileMode.write);
    } on Object catch (error) {
      await failAfterPlugins('cannot open --log-file "$path": $error');
    }
    logTeeFile = tee;
    io = TeeCliIO(terminalIo, tee.writeStringSync);
    if (parsed.logFile == null) {
      io.writeln('note: --log-file "$path" from the FA_LOG_FILE env var');
    }
  }
  // HEP events mode (issue #155): resolved below with the writer; the
  // assignment happens once `parsed.output` is known — see HepEventsIO.
  // The one boot notice for env preconfig (same channel as the raw-mode

  // The FA_PROVIDER_* notice: names the declaration (type, resolved name,
  // key ref — or its keyless absence) — never the key value. The pinned
  // declaration is the session default for every model role; a keyless
  // declaration pins too (gh-1570 AC8 — the pin carries the empty key),
  // and the note below says when roles: still outranks it.
  if (faPreconfig case final preconfig?) {
    io.writeln(
      'note: provider ${preconfig.name} (${preconfig.spec.name}) '
      'from FA_PROVIDER_* env — key: '
      '${preconfig.apiKeyEnvVar ?? 'none (keyless endpoint)'}'
      '${preconfig.thinkingLevel == null ? '' : '; thinkingLevel: ${preconfig.thinkingLevel}'}',
    );
    // gh-1570 (AC2/E6): the validated binding identity, echoed once —
    // the `wire:` override in particular must never be invisible (a
    // silenced dialect check is asserted, not forgotten).
    io.writeln('note: binding — ${preconfig.binding.echo()}');
    // gh-1624: a dialect mismatch that is UNVERIFIED rather than fatal
    // (vendor-prefixed model id on an unknown/private endpoint — the
    // translating-proxy class) rides the binding as a warning; the boot
    // says it once, loudly, and proceeds.
    for (final warning in preconfig.binding.warnings) {
      io.writeln('warning: binding — $warning');
    }
    // A declared level on an adapter that is not wired to the
    // config-carried level is carried but never sent — say so once
    // instead of silently ignoring it (issue #734 E1). gh-1426 wired the
    // openai-completions family, google, and anthropic to the
    // model-carried level; the own-transport adapters (dial, copilot,
    // chatgpt-codex) keep their own options and still ignore it — keyed
    // on the adapter KIND (copilot/dial ride an openai-completions api
    // name without the openai-completions stream path).
    if (preconfig.thinkingLevel != null &&
        thinkingUnwiredAdapterKinds.contains(preconfig.spec.kind)) {
      io.writeln(
        'note: the ${preconfig.spec.kind} adapter is not wired to the '
        'config-carried thinkingLevel — the declared level is carried '
        'but unused',
      );
    }
    if (defaultRoleResolved) {
      io.writeln(
        preconfig.apiKeyEnvVar == null
            ? 'note: FA_PROVIDER_* keyless preconfig is the session default '
                  '— all model roles resolve to it unless roles: pins a '
                  'chain (gh-1570: the bench measures the preconfigured '
                  'provider)'
            : 'note: FA_PROVIDER_* preconfig is the session default — all '
                  'model roles resolve to it unless roles: pins a chain',
      );
    }
  }
  // The per-provider tuning boot notes (issue #1398): one line per
  // seeded entry naming the effective values and where each resolved —
  // next to the model line, never a silent override.
  for (final notice in tuningNotices) {
    io.writeln(notice);
  }
  // The capability resolver's loud notes for the booted model (gh-1426):
  // gate drops (E3), endpoint divergences (E1), catalog-miss warnings
  // (E4) — a pin the resolver dropped or overrode is never silent at
  // boot. Roles-chain models carry the same notes on the Model; the
  // /model-edit status surface renders them there.
  printCapabilityBootNotes(model, io.writeln);
  // The provider-queue boot notes: winning scope + shadowed scopes —
  // the loud handover, never a silent degrade (issue #418).
  for (final notice in queueNotices) {
    io.writeln(notice);
  }
  // gh-1624 (review r2): the queue lane's unverified binding mismatches.
  for (final warning in queueBindingWarnings) {
    io.writeln(warning);
  }
  if (io.isInteractive && !io.supportsRawMode) {
    io.writeln(
      'note: this terminal does not support raw-mode input; '
      'interactive slash/model menus are unavailable.',
    );
  }

  // `fa serve --a2a [--port N] [--token T]` — mount this agent as an A2A
  // endpoint (Phase 5b). Uses the fully-resolved model/key/provider. The
  // endpoint also accepts cross-machine fabric mail (issue #27 phase 3):
  // inbound faMail envelopes deposit into this project's file inboxes.
  if (serve.serveA2a) {
    final port = serveFlagInt(args, '--port', 8300);
    final token = serveFlagStr(args, '--token');
    final projectFabric = projectMessagingRepository(
      env: cliEnv,
      sessionRoot: sessionRoot,
      homeDir: home,
    );
    await serveA2a(
      model: model,
      provider: provider,
      apiKey: apiKey,
      port: port,
      token: token,
      mailSink: (envelope) =>
          A2aMailGateway.accept(envelope, fabric: projectFabric),
    );
    await teardownPlugins();
    exit(0);
  }
  // `fa serve --bridge [--port N] [--token T]` — mount the loopback
  // browser bridge over this project's messaging fabric. The token comes
  // from --token or `.fah/bridge/token` (mint-if-absent, mode 0600).
  if (serve.serveBridge) {
    final port = serveFlagInt(args, '--port', bridgeDefaultPort);
    final tokenFlag = serveFlagStr(args, '--token');
    await runBridgeServer(
      messaging: projectMessagingRepository(
        env: cliEnv,
        sessionRoot: sessionRoot,
        homeDir: home,
      ),
      root: cwd,
      port: port,
      token: tokenFlag,
      version: packageVersion,
    );
    await teardownPlugins();
    exit(0);
  }
  // `late` so the onProviderChanged closure can reach the agent (to attach
  // the secret redactor on a runtime token) before the variable is assigned.
  late final AgentCli cli;
  // The live third-party skills consent (`skills:` config section): the
  // startup dialog and `/skills access` change it — persisted via
  // persistConfig.
  var skillsAccess = saved.skillsAccess;
  // The RUNTIME `tools:` availability scope: the `--tools` flag wins over
  // the `FA_TOOLS` env twin (the flag is already parsed into
  // effective.tools). A malformed env spec is a hard startup error — a
  // typo must never silently enable a tool the user meant to disable.
  ToolsConfig? runtimeTools;
  try {
    final flagTools = effective.tools;
    runtimeTools = flagTools != null && !flagTools.isEmpty
        ? flagTools
        : toolsSpecFromEnv(Platform.environment);
  } on ConfigException catch (error) {
    await failAfterPlugins('invalid --tools/FA_TOOLS spec: ${error.message}');
  }

  // The tool-load preset (issue #680): `--omp` wins over the
  // `FA_AGENT_MODE` env twin, which wins over `agent.mode` config. An
  // unknown env/config label is a hard startup error — a typo must never
  // silently boot the default mode.
  AgentLoadMode loadMode;
  try {
    loadMode = resolveAgentLoadMode(
      flagOmp: effective.ompMode,
      envMode: Platform.environment['FA_AGENT_MODE'],
      configMode: saved.agentLoadMode,
    );
  } on ArgumentError catch (error) {
    await failAfterPlugins('invalid load mode: ${error.message}');
  }

  // Per-folder model memory: mirror the active triple into the folder's
  // state file (the LIVE cwd — a resumed session re-points `cliEnv.cwd`),
  // so the next `fa` in that folder restores this model, not the global
  // last-switch. Declared before `cli` because the model/provider change
  // callbacks below call it; `cli` is `late final` and only reached from
  // the closures after the assignment.
  Future<void> persistFolderModelState() async {
    await saveFolderModelState(
      cliEnv,
      sessionsRoot: sessionRoot,
      cwd: cliEnv.cwd,
      providerKind: cli.providerKind,
      modelId: cli.agent.state.model.id,
      baseUrl: cli.agent.state.model.baseUrl,
      // The active saved entry (gh-1000): the pin makes the next restore
      // land on the same account's key, not the first endpoint match.
      customProvider: cli.activeCustomProviderName,
    );
  }

  // The loopback browser-bridge handle: shared by `/browser connect` and
  // the browser tools' controller (the controller resolves lazily).
  final bridgeHandle = FaBrowserBridgeHandle(
    env: cliEnv,
    sessionRoot: sessionRoot,
    homeDir: home,
    faVersion: packageVersion,
    providers: saved.customProviders,
    keys: keyCache,
  );

  // The execution env shared by the CLI config (tools, session storage)
  // and the presence store (live-session heartbeats) — see `cliEnv` above.
  // Backend agent mode (issue #155): `--output events[=full]` turns
  // stdout into a HEP v1 JSONL stream owned by the HepWriter; the CLI's
  // prose deltas are dropped (frames carry them) and diagnostics keep
  // flowing to their channel. `--attach` files ride the first user
  // message as image blocks.
  final eventsMode = headlessPrompt != null && parsed.output != null;
  // Stream-json mode (issue #695): `--output-format stream-json` (alias
  // `--mode json`) turns headless stdout into pi-shaped NDJSON agent
  // events owned by the StreamJsonWriter — same stdout-exclusivity rule
  // as HEP events mode: prose writes are dropped (the frames carry them),
  // diagnostics keep their stderr channel.
  final streamJsonMode =
      headlessPrompt != null && parsed.outputFormat == 'stream-json';
  final hep = eventsMode
      ? HepWriter(
          emit: writeHepLine,
          fahVersion: packageVersion,
          toolArgs: parsed.output == 'events=full'
              ? HepToolArgs.full
              : HepToolArgs.summary,
          redactionPipeline: redactionPipeline,
        )
      : null;
  final streamJson = streamJsonMode
      ? StreamJsonWriter(emit: writeStreamJsonLine)
      : null;
  final attachedImages = <ImageContent>[];
  final attachReferences = <String>[];
  for (final attachment in parsed.attachments) {
    final file = File(attachment);
    if (!file.existsSync()) {
      await failAfterPlugins('--attach: no such file: $attachment');
    }
    final bytes = file.readAsBytesSync();
    final mime = sniffMime(bytes);
    if (mime == unknownAttachMime) {
      // Not an image (magic-byte sniff missed): pass through as a path
      // reference — the same marker positional file-as-prompt uses — so
      // the agent opens it with its tools instead of a provider-rejected
      // octet-stream image block (issue #196).
      attachReferences.add(attachPathReference(file.absolute.path));
    } else {
      attachedImages.add(
        ImageContent(data: base64Encode(bytes), mimeType: mime),
      );
    }
  }
  if (eventsMode || streamJsonMode) {
    // Stdout purity: deltas ride frames; diagnostics keep their channel
    // (and still tee to --log-file via the wrapper chain).
    io = HepEventsIO(io);
  }

  // The TUI predicate, shared with the HID gate below: a headless run
  // never polls the HID state, so it never pays for the probe.
  final useTui =
      headlessPrompt == null && stdout.supportsAnsiEscapes && io.isInteractive;
  // From here the TUI (when it starts) owns the terminal: a late
  // best-effort banner must not paint into its frame (issue #1377 r4).
  if (useTui) autoUpdateTuiOwnsScreen = true;
  // Shift+Enter HID polling (issue #355): resolved ONCE at startup, off
  // the UI isolate — a CoreGraphics call wedged by a GUI-less session
  // (SSH) must never block the REPL. Null: modifier-encoding terminals
  // still deliver Shift+Enter on the wire (kitty, legacy ESC CR).
  final hidShiftPressed = useTui
      ? await resolveHidShiftPressed(isMacOS: Platform.isMacOS)
      : null;

  // The harness mode (issue #679): `--pi` wins over `FA_PI_MODE` wins
  // over the config `agent.mode` (AC3). `saved` is already loaded here;
  // the wiring consumes the resolved value via `config.agentMode`.
  // The parsed [CliArgs.piMode] is the single reader of the flag — a raw
  // argv scan disagrees when a value flag consumes the token
  // (`fa --model --pi` parses as `model: '--pi'`, `piMode: false`).
  final harnessMode = resolveHarnessMode(
    flag: parsed.piMode,
    env: Platform.environment,
    configMode: saved.agentMode,
  );

  // The ONE markdown-surface resolution for the process (issue #774):
  // the same resolution pins the palette the markdown engine and the CLI
  // styling emit, so the two can never diverge (NO_COLOR / TERM=dumb
  // fold to null here).
  final markdownSurface = resolveMarkdownSurface(
    ansiSupported: stdout.supportsAnsiEscapes,
    environment: Platform.environment,
    noFormatFlag: parsed.noFormat,
    width: io.columns,
  );

  // Fresh install (issue #969): an interactive REPL boot with NOTHING
  // configured — no saved custom providers, no persisted provider switch,
  // no explicit provider/model/endpoint declaration, no roles or queue
  // driving the boot, and no key resolving anywhere — opens the guided
  // add-provider wizard before the first prompt instead of the default
  // provider's "no key set" banner noise. Headless (-p / prompt args)
  // never gets the flag; its hard key gate stays byte-identical. Two
  // explicit boot modes are also excluded: a named `--session` resume is
  // never a fresh install, a `--resume` boot re-enters an existing
  // session the same way, and the pi benchmark profile (`--pi` /
  // FA_PI_MODE / `agent.mode: pi`) must stay deterministic.
  final freshInstallProviderFlow =
      headlessPrompt == null &&
      !wireServe.wireServe &&
      !applyFolderModel &&
      parsed.model == null &&
      !parsed.providerExplicit &&
      parsed.baseUrl == null &&
      faPreconfig == null &&
      !defaultRoleResolved &&
      queueRuntime == null &&
      effective.session == null &&
      !effective.resume &&
      harnessMode == null &&
      saved.providerKind == 'openai-completions' &&
      saved.baseUrl == providerCatalog['openrouter']!.defaultBaseUrl &&
      // The customProviders emptiness mirrors the pure decision's first
      // check (startup.dart) on purpose: the unit-tested function owns the
      // semantics; the glue names the term it gates on for readability.
      saved.customProviders.isEmpty &&
      freshInstallProviderState(
        customProviders: saved.customProviders,
        keys: keyCache,
        env: Platform.environment,
      );

  // Plugin/extension wiring failures (the E6/E7 extension guards over
  // .fah/packages.yaml) are user-config errors: they ride the friendly
  // fail channel like every other boot-path ConfigException — never the
  // zone crash handler (review #1390: duplicate plugin tool ids were
  // landing as "fa crashed" + a crash.log append).
  final networkPresence = await restoreNetworkPresence(
    sessionRoot: effective.sessionRoot ?? defaultSessionRoot(),
  );
  try {
    cli = AgentCli(
      // Same source of truth as the palette (issue #778 round 2): chrome
      // (status line, keyhints, warnings) styles iff the resolved theme
      // profile exists — NO_COLOR / TERM=dumb degrade the whole session,
      // not just the markdown.
      useColor: headlessPrompt == null && markdownSurface.profile != null,
      environment: Platform.environment,
      useTui: useTui,
      version: packageVersion,
      // The double-press Ctrl+C window (issue #830): the 3 s contract, or
      // the kSigintWindowEnvVar test-seam override resolved HERE (the only
      // dart:io context — lib/src stays pure). One instance for both input
      // paths (ACX.5) rides the cli into the TUI.
      sigintPolicy: SigintPolicy(
        window:
            resolveSigintWindowOverride(env: Platform.environment) ??
            kSigintPressWindow,
      ),
      // Markdown parity (issue #774): every non-TUI surface renders
      // assistant markdown through ONE policy — resolveMarkdownSurface
      // above (pipes stay byte-identical raw; NO_COLOR / TERM=dumb degrade
      // to plain; --no-format / FA_NO_FORMAT (truthy values, like
      // FA_PI_MODE) force raw; width is the stdout terminal width at
      // process start, irrelevant in raw mode).
      markdownSurface: markdownSurface,
      config: AgentCliConfig(
        networkPresence: networkPresence,
        // Issue #1552 AC4: the roles-drop warning re-prints into the TUI
        // notice stream (stderr alone is invisible in the alternate screen).
        rolesDropNotice: rolesDropNotice,
        wakeExecutable: wakeExecutable(),
        // gh-1556: the seeded session deadline (env < flag; `/timer`
        // adjusts it live). Unarmed keeps the whole feature off —
        // byte-for-byte today's behavior.
        deadline: sessionDeadline,
        // The dispatch below: a prompt argument is a headless run (autonomous
        // supervision default); an interactive REPL/TUI session defaults to
        // advisory — a human is present (gh-1054 review).
        headlessRun: headlessPrompt != null,
        // Marathon-session resume parses its multi-hundred-MB tail off the
        // UI isolate (issue #503); the isolate executor is IO-only.
        parseExecutor: const IsolateSessionParseExecutor(),
        // The folder state's saved provider entry (gh-1000 AC1): the CLI
        // starts with that entry active — its key slot serves the restored
        // model and its name shows in the status bar.
        activeCustomName: folderPinnedEntry?.name,
        model: model,
        apiKey: apiKey,
        providerKind: provider,
        redactionPipeline: redactionPipeline,
        // Issue #1408 AC1: a bench/unattended boot relocates the bash-job
        // logs outside the task workspace (the in-container twin of the
        // runner's $RUNNER_TEMP). Null keeps <cwd>/.fah/bash_jobs.
        jobLogDir: jobLogDirOverride(Platform.environment),
        spills: spillsConfig,
        // The resolved console/file log dial (issue #2117): flag > env >
        // project config > user config > defaults; headless stdout is
        // only filtered when the flag/env made the level explicit.
        logging: loggingSettings,
        // gh-1746: the opt-in sessions retention policy (user config);
        // null = the section is absent — no sweep, no note (AC1).
        sessionsRetention: saved.sessions,
        projectContext: projectContextConfig,
        // Per-provider proxy bindings (issue #1921) ride the loaded config.
        providerNetworks: saved.providerNetworks,
        // Shared by the env config and the presence store below.
        env: cliEnv,
        // fa_cube sandbox profile (Phase 1): clamps fs + shell ops to the
        // cube's policies; `/cube` inspects and switches it live. The OS
        // name feeds the backend description (lib/src stays dart:io-free).
        cubeSpec: cubeSpec,
        cubeSource: cubeSource,
        osName: Platform.operatingSystem,
        // Real-symlink resolution for the cube fs guard (lib/src stays
        // dart:io-free; the executable owns the probe).
        fsProbe: const LocalCubeFsProbe(),
        // The banner names the key env var in play (name only, never the
        // value); the catalog maps the effective provider to its var names.
        // A name counts as set when the environment OR the secure store has
        // it; the value resolves env-first.
        envVarIsSet: (name) =>
            (Platform.environment[name] ?? '').isNotEmpty ||
            keyCache.read(name) != null,
        // `/provider` resolves the target provider's key from the environment
        // (or the secure store) when no explicit token is passed.
        envVarValue: (name) {
          final value = Platform.environment[name];
          if (value != null && value.isNotEmpty) return value;
          return keyCache.read(name);
        },
        // The enumerable env view the provider-queue scope AND its secret
        // sweep re-resolve through (gh-1781 review r1): the quota-feed
        // rebind and the queue-edit reload rebuild the runtime from this
        // view — handing the same map the boot resolved (`Platform.
        // environment`) keeps the rotation stack (`NAME_2`, `NAME_3`, …)
        // in the rebuilt `ApiKeyRing`s instead of silently dropping to
        // single-key rings. Resolution behavior is unchanged (null would
        // read the same process environment).
        providerQueueEnv: Platform.environment,
        // herdr pane self-report (issue #1481): the gate reads the pane env
        // herdr exports to every pane process; each report spawns the pane's
        // herdr binary fire-and-forget (reporter-side short timeout, silent
        // on failure). Outside herdr the reporter is inert.
        herdrEnvLookup: (name) => Platform.environment[name],
        // Kill-on-timeout with drained stdio (bin/fah_herdr_spawn.dart,
        // unit-pinned by test/bin_herdr_spawn_drain_test.dart): the
        // reporter abandons a slow report (2s, silent), but the subprocess
        // must not linger — it is killed inside the kill window so a
        // wedged herdr can't leak one process per state transition, and
        // its stdout/stderr are drained so a chatty herdr can't block on
        // a full pipe until that window.
        herdrSpawn: spawnHerdrReport,
        // `/key` manages the platform secure store; `/provider ... <token>`
        // persists the token there.
        secureKeys: keyCache,
        // Saved custom providers (`customProviders:` config section): the
        // picker lists them first, the wizard appends, /model rewrites the
        // active entry's last-used model — all persisted via persistConfig.
        // The registry folds same-auth-domain duplicates onto one record
        // (#706); each merge surfaces as a named boot note. stderr, never
        // stdout: in --output events mode stdout is the strict-JSONL HEP
        // stream, and headless answers read it too — a plain-text note
        // there corrupts the channel (same rule as [CliIO.writeln]'s
        // headless branch).
        customProviders: CustomProviderRegistry(saved.customProviders)
          ..mergeNotes.forEach(stderr.writeln)
          // gh-1226 AC3: key slots an older build doubled (an entry named
          // `z.ai` on host `api.z.ai` persisted `FA_KEY_API_Z_AI_Z_AI`):
          // resolution still probes the stored slot, so nothing breaks —
          // the note names the canonical slot to move the value to.
          ..keyNameMigrationNotes.forEach(stderr.writeln),
        freshInstallProviderFlow: freshInstallProviderFlow,
        sessionRoot: sessionRoot,
        // Backend agent mode (issue #155): a graceful SIGTERM/SIGINT
        // cancel leaves a resumable partial transcript.
        persistAbortedPartials: eventsMode,
        // The same launch-pin rule the boot restore used: explicit
        // --model/--provider/--base-url or an FA_PROVIDER_* preconfig wins
        // over per-folder memory, including later session switches.
        folderModelStateApplies: applyFolderState || folderState == null,
        // Live-session presence: the running CLI heartbeats its session so
        // the Fa app (sharing the sessions root on macOS) marks it live and
        // can attach. Null where the root is process-local (tests). The
        // pid probe (gh-1660) lets the same store's sweep tell a dead
        // heartbeat (delete) from a suspended process (keep).
        presenceStore: FileSessionPresenceStore(
          env: cliEnv,
          root: sessionRoot,
          pidAlive: probePidAlive,
        ),
        // gh-2764 (AC1): the production CLI owns session ownership — the
        // nullable config field is a test/web seam only. This is the REAL
        // composition root for interactive line mode, TUI, headless and
        // wire-serve alike; removing this argument re-opens the
        // two-terminal co-drive hole (REG-1 pins it in
        // test/bin_main_wiring_reg_test.dart).
        leaseStore: FileSessionLeaseStore(env: cliEnv),
        // Diagnostic-only tty metadata (AC3, E12): ssh sets SSH_TTY, most
        // local terminals set TTY — prefer the direct one, fall back to
        // the ssh one, else the banner renders `tty unknown`.
        leaseTerminal:
            Platform.environment['TTY'] ?? Platform.environment['SSH_TTY'],
        processId: pid,
        // Sleep prevention (issue #325, oh-my-pi port): one assertion for
        // the whole session — caffeinate on macOS (bound to our pid by
        // `-w`), systemd-inhibit on Linux, a clean no-op elsewhere. The
        // runner is the injection seam: tests never get one, so no unit
        // test spawns a real helper.
        powerSleepPrevention:
            saved.powerSleepPrevention ?? PowerAssertionLevel.idle,
        powerRunner: hostPowerRunner(pid: pid),
        // Provider quota monitoring (issue #823): badge opt-in (default off)
        // + cache TTL; the http client stays the shared provider keep-alive.
        quotaBadge: saved.quota.badge,
        quotaTtl: Duration(minutes: saved.quota.ttlMinutes),
        sessionName: effective.session,
        resume: effective.resume,
        visionConfig: visionConfig,
        transcribeConfig: transcribeConfig,
        voiceAudioFactory: createCliVoiceAudioEdge,
        // gh-1984: the read auto-route re-resolves the slot per read
        // (flag override kept); the audio/video read notes are the CLI
        // surface's opt-in.
        visionResolver: resolveVisionConfig,
        mediaFileReadNotes: true,
        webSearchConfig: WebSearchConfig(secrets: webSearch),
        sqliteEngine: const Sqlite3Engine(),
        // The lsp tool: the io-side process transport spawns `dart
        // language-server` (and any server from .fah/lsp.json); the host pid
        // lets servers exit when this process dies.
        lspConfig: LspToolConfig(
          transportFactory: ioLspTransportFactory,
          processId: pid,
        ),
        // MCP servers (`mcp:` config section): the io-side factory spawns
        // stdio servers; remote (HTTP) servers work everywhere. Servers
        // connect in the background and register mcp__<server>__<tool> tools.
        mcpConfig: saved.mcp == null
            ? null
            : McpToolConfig(
                config: saved.mcp!,
                transportFactory: ioMcpTransportFactory,
              ),
        // A2A remote agents (`a2a:` config section, Phase 5a): pure-Dart HTTP
        // client, connects lazily per server.
        a2aConfig: saved.a2a,
        // JS extensions (#32): per-extension isolated QuickJS engines — the
        // io-side runtime spawns `qjs` (FA_QJS_BIN override) speaking the
        // stdio transport. Engine absence degrades per-extension (E1), never
        // blocks boot.
        extRuntimeFactory: (_) => QjsProcessRuntime(),
        // `/browser connect` + the browser tools' controller: one handle
        // owning the loopback bridge over the launch-cwd fabric (both
        // implemented above).
        browserBridgeHandle: bridgeHandle,
        browserController: bridgeHandle.browserController,
        plugins: resolved.plugins,
        pluginConfig: resolved.config,
        hubFabric: resolved.hubFabric,
        dapDisplayNameResolver: () =>
            HubPluginHost.dapDisplayNameFor(hubPlugin),
        // Fabric discovery (issue #27 phase 2): capabilities from the
        // `fabric:` config section; the OS hostname enables `name@machine`
        // addressing (null when the platform cannot name the host).
        agentCapabilities: saved.fabric?.capabilities ?? const [],
        // Wake-gating knobs (issue #2226): the `messaging:` section.
        messaging: saved.messaging,
        machineName: localMachineName(),
        promptTemplateDirs: promptTemplateDirs,
        initialMode: effective.mode!,
        systemPrompt: flagSystemPrompt,
        promptOverrides: promptOverrides,
        approvalMode:
            approvalModeFromLabel(saved.approvalMode) ?? ApprovalMode.yolo,
        alwaysAllowTools: saved.allowedTools.toSet(),
        runtimeTools: runtimeTools,
        agentMode: harnessMode,
        loadMode: loadMode,
        misuseBreaker: saved.misuseBreaker,
        identicalCallExemptTools: saved.identicalCallExemptTools.toSet(),
        compactionEngine: compactionEngine,
        compactionJudgeBudgetSeconds: compactionJudgeBudgetSeconds,
        compactionTuning: compactionTuning,
        wireDump: wireDump,
        trajectoryRequestBlobs: trajectoryRequestBlobs,
        trajectoryRequestBlobMaxMb: trajectoryRequestBlobMaxMb,
        trajectoryRequestBlobMaxBytes: trajectoryRequestBlobMaxBytes,
        trajectoryRequestBlobTtlDays: trajectoryRequestBlobTtlDays,
        contextWindowCap: contextWindowCap.cap,
        contextWindowCapSource: contextWindowCap.source,
        stuckTool: saved.stuckTool,
        foregroundCall: saved.foregroundCall,
        subagents: saved.subagents,
        jobs: saved.jobs,
        headless: saved.headless.withCompactOnExitPrecedence(
          // gh-2892 AC1: `--[no-]compact-on-exit` > `FA_COMPACT_ON_EXIT`
          // > `headless.compactOnExit` > default. The malformed-env check
          // runs inside the merge (fails fast at boot, E1) even when a
          // flag would have overridden it.
          flag: parsed.compactOnExit,
          env: Platform.environment,
        ),
        // The gh-1198 thinking stream: the `--stream-thinking` flag wins
        // over the `output.streamThinking` config for this run.
        streamThinking: resolveStreamThinking(
          flag: parsed.streamThinking,
          configValue: saved.streamThinking,
        ),
        // The gh-1433 thinking-scoped silence hatch (the parser rejects it
        // together with --stream-thinking).
        noStreamThinking: parsed.noStreamThinking,
        modelRolesResolver: rolesResolver,
        providersQueueRuntime: queueRuntime,
        // The live models config (`models:` section): `/models set`/`remove`
        // mutate its media slot overrides and `/model <name>` resolves its
        // custom model definitions — persisted via persistConfig. The SAME
        // instance the media-slot resolvers read (liveModels above), so a
        // mid-session slot edit applies without a restart.
        modelsConfig: liveModels,
        onModelsConfigChanged: () async => persistConfig(),
        homeDir: home,
        tuiTheme: saved.tuiTheme,
        // TTSR stream rules: user config (~/.fah/config.yaml `ttsr:`) merged
        // with project rules (.fah/rules.yaml), project first.
        ttsr: resolveTtsr(saved, cwd),
        // Project-level .fah/config.yaml memory: wins over the user one.
        memoryConfig: loadProjectMemoryConfig(cwd) ?? saved.memory,
        // gh-2607 revision v1.1: the git file layer — the committed
        // `.fah/memory/` tree (content-addressed notes + tombstones) is
        // imported at boot and re-projected on every project mutation,
        // so a fresh checkout carries prior legs' memory with no backend
        // (AC8). Bound with the boot cwd + the same resolved `memory:`
        // section the controller uses; a failing layer degrades visibly
        // (the controller's onDegrade), it never breaks memory ops.
        memoryGitMirror: MemoryGitMirrorIo(
          env: cliEnv,
          storeDir:
              (loadProjectMemoryConfig(cwd) ??
                      saved.memory ??
                      const MemoryConfig())
                  .resolveProjectPath(cwd),
        ),
        // The saved cube default (the `cube:` section): the settings-hub
        // Cube sandbox flow rewrites it — persisted via persistConfig.
        cubeSettings: saved.cube,
        onCubeSettingsChanged: () async => persistConfig(),
        // DAP / Hub settings flow: the snapshot seam resolves the effective
        // config (env > `hub:` section > `~/.dap/config.json` > defaults)
        // through the hub client and overlays the live plugin status — local
        // reads only, never a network dial. A missing/failed probe keeps the
        // flow honest about the state.
        dapHubState: () async {
          // Single parse source: the same loaded packages.yaml map the
          // plugin system consumes (loadPackagesConfig already flattened
          // the yaml tree to plain Dart values).
          final hubSection = resolved.config['hub'];
          final settings = resolveDapSettings(
            config: HubConfig.fromMap(
              hubSection is Map<String, dynamic> ? hubSection : const {},
              Platform.environment,
            ),
            environment: Platform.environment,
          );
          try {
            final status = await hubPlugin.status();
            return DapHubSnapshot(
              supported: true,
              url: status.url ?? settings.url,
              name: status.name ?? settings.name,
              agentId: status.agentId,
              channels: status.channels,
              connected: status.connected,
            );
          } on Object {
            // The plugin never started (opted out, or the connect failed):
            // report the resolved config without a live connection.
            return DapHubSnapshot(
              supported: true,
              url: settings.url,
              name: settings.name,
              channels: const [],
              connected: false,
            );
          }
        },
        onDapHubConfigChanged: ({url, name}) => persistDapConfig(
          url: url,
          name: name,
          file: defaultDapConfigFile(),
        ),
        onModelChanged: (_) async {
          await persistConfig();
          await persistFolderModelState();
        },
        // `/provider` switches: redact an explicitly passed session token so
        // it cannot leak into tool results or session files, then persist the
        // new provider/model/baseUrl triple (never the key itself).
        onProviderChanged: (kind, key) async {
          if (key.isNotEmpty) {
            redactor.register('/provider token', key);
            redactionPipeline?.registerSecret(key);
            // A keyless startup never attached the redactor; a runtime token
            // still gets masked from here on.
            if (!redactorAttached) {
              attachSecretRedactor(cli.agent, redactor);
              redactorAttached = true;
            }
          }
          await persistConfig();
          await persistFolderModelState();
        },
        // `/key set` stored a secret: mask it from here on (same lazy attach).
        onSecretStored: (name, value) {
          redactor.register(name, value);
          redactionPipeline?.registerSecret(value);
          if (!redactorAttached && !redactor.isEmpty) {
            attachSecretRedactor(cli.agent, redactor);
            redactorAttached = true;
          }
        },
        // `request_secret` tool granted a secret: same redactor lazy attach.
        onSecretGranted: (name, value) {
          redactor.register(name, value);
          redactionPipeline?.registerSecret(value);
          if (!redactorAttached && !redactor.isEmpty) {
            attachSecretRedactor(cli.agent, redactor);
            redactorAttached = true;
          }
        },
        onModeChanged: (_) async => persistConfig(),
        onApprovalChanged: () async => persistConfig(),
        // gh-1572 rework: the settings-hub flows write ~/.fah/config.yaml
        // directly (surgical validated-yaml upserts, drop-key edits).
        // Re-sync the boot snapshot after every sanctioned write so the
        // next persistConfig renders the freshest on-disk truth instead
        // of re-rendering the stale boot values over the flow's write.
        // A reload failure (unparseable file) keeps the previous
        // snapshot — the next save refuses loudly through its own
        // merge-step parse, same as before this hook existed.
        onUserConfigFileChanged: () async {
          try {
            saved = loadCliConfig(home);
          } on ConfigException {
            // Keep the previous snapshot (see above).
          }
        },
        // Global `tools:` toggles (`/tools <id> global`): the CLI owns the
        // live scope; persistConfig writes it back (see below).
        onToolsConfigChanged: () async => persistConfig(),
        // Third-party skills consent (`skills:` config section): the startup
        // dialog and `/skills access` set it; shell `!`cmd`` injections in
        // skill bodies follow `disableShellExecution`.
        skillsAccess: saved.skillsAccess,
        skillsDisableShellExecution: saved.skillsDisableShellExecution,
        skillsLiveRediscovery: saved.skillsLiveRediscovery,
        // Global per-skill toggles (`skills:` config section, issue #1151):
        // the CLI owns the live view; persistConfig writes it back.
        skillToggles: saved.skillToggles,
        onSkillsAccessChanged: (access) async {
          skillsAccess = access;
          await persistConfig();
        },
        onSkillTogglesChanged: () async => persistConfig(),
        // Shift+Enter in the TUI: HID polling when the startup gate allows
        // it (issue #355) — null over SSH, under FA_TUI_SHIFT_HID=0, after
        // a probe timeout, and on non-macOS hosts.
        isShiftPressed: hidShiftPressed,
        // Mouse capture is ON by default (wheel scrolls the session view —
        // in the alternate screen the terminal has no native scrollback, so
        // without capture two-finger scroll does nothing). FA_TUI_MOUSE=0
        // opts out for always-on native select-to-copy.
        tuiMouseCapture: envNotFalsy('FA_TUI_MOUSE'),
        // DEC 2026 synchronized output: auto-detect by default; FA_TUI_SYNC
        // forces it on (terminals without DECRQM answers) or off (fallback).
        tuiSyncOutput: envTristate('FA_TUI_SYNC'),
        // The omp band composer (#806): on unless `tui.classic: true` pins
        // the legacy chrome byte-identically.
        tuiClassic: saved.tuiClassic,
        // gh-1636: the compaction-report detail opt-in (default false —
        // auto-folds print the one-line marker).
        showCompactionDetails: saved.tuiShowCompactionDetails,
        statusLine: saved.statusLine,
        agentLoadMode: saved.agentLoadMode,
        // `/update` (issue #1377): the engine lives in bin/self_manage.dart
        // and lib stays dart:io-free, so the command calls back into this
        // closure — check, apply, spawn the successor, exit(0) on success;
        // print + stay alive on any failure. The LIVE session id rides
        // into the successor argv (appended only when the argv itself does
        // not carry one), so the conversation survives the restart.
        updateCommand: (sessionId) => _runSlashUpdate(
          currentVersion: packageVersion,
          launchArgs: successorArgs(args, sessionId),
          writeln: io.writeln,
        ),
        // The settings-hub row reads the live policy (slice B): seed it from
        // the loaded `auto_update:` section.
        autoUpdate: saved.autoUpdate,
      ),
      io: io,
    );
  } on ConfigException catch (error) {
    await failAfterPlugins(error.message);
  }
  // The media-slot resolvers' live main connection (gh-1984 review thread
  // 10): from here the accessors read the CLI's live key/model — a
  // mid-session `/provider` switch re-points the same-host main-key reuse
  // instead of leaving the boot-resolved pair pinned.
  mediaMainConnection = cli;
  if (redactorAttached) attachSecretRedactor(cli.agent, redactor);

  // Issue #823: boot builds the queue runtime before the CLI (and its
  // quota service) exist — rebind once so depletion hints steer the
  // resolver from the first turn. No-op without a configured queue.
  await cli.attachProviderQueueQuotaFeed();

  persistConfig = () async {
    await saveCliConfig(
      home,
      // gh-1572: [saved] is the BASE — every parsed section rides along
      // (copyWith), so a save can never reset a field the boot did not
      // mention (the old fresh-`CliConfig` construction silently dropped
      // spills/subagents/jobs/headless/agent/quota/tui/trajectory/waiting
      // on every boot). Only the session-live overlays are applied on
      // top; saveCliConfig's disk-preservation backstop additionally
      // re-attaches any top-level block the emitter omits. The rework's
      // onUserConfigFileChanged hook keeps [saved] fresh against the
      // sanctioned mid-session writes (settings-hub upserts and key
      // drops), so the base never re-renders over a newer edit.
      saved.copyWith(
        // The provider/model triple is per-folder now (folder_model_state):
        // keep the LOADED seed in the global config so a `/model` or
        // `/provider` switch in one workspace never leaks into the others
        // across restarts — the switch persists through the folder's state
        // file instead, and explicit --model/--provider/--base-url still
        // win per launch. copyWith keeps [saved]'s triple unless the live
        // resolver/registry replaced it below.
        mode: cli.currentMode.name,
        approvalMode: cli.approval.mode.label,
        allowedTools: cli.approval.alwaysAllowedTools,
        // Roles: the live resolver's config (a `/model` switch re-pins the
        // default chain, the settings-hub agent-models flow pins the
        // smol/subagent chains — possibly creating the resolver on demand).
        modelRoles: cli.config.modelRolesResolver?.config ?? saved.modelRoles,
        // Saved custom providers (the live registry the CLI mutates).
        customProviders:
            cli.config.customProviders?.entries ?? saved.customProviders,
        // Models config (the live instance `/models set`/`remove` mutates).
        models: cli.config.modelsConfig ?? saved.models,
        // MCP servers (the live config — re-read on `/mcp reload`).
        mcp: cli.config.mcpConfig?.config ?? saved.mcp,
        // Third-party skills consent (mutable via the startup dialog and
        // `/skills access`); shell-execution policy is static per session.
        skillsAccess: skillsAccess,
        // The live global `skills:` toggles (read from the loaded config,
        // updated by `/skills <name> global`); null before the first
        // resolution, in which case the loaded section is kept as-is.
        skillToggles: cli.globalSkillToggles ?? saved.skillToggles,
        // The saved cube default (the live value the Cube sandbox flow
        // rewrites; `saved.cube` keeps the section when nothing changed).
        cube: cli.config.cubeSettings ?? saved.cube,
        // The live global `tools:` scope (read at boot, updated by
        // `/tools <id> global`); null until the first availability
        // rebuild, in which case the loaded section is kept as-is
        // (project/runtime scopes stay live and are never persisted).
        tools: cli.globalTools ?? saved.tools,
        // `compaction:` rides along from [saved] — the LOADED global
        // value, never the settings-hub's live override
        // (AgentCliConfig.liveCompactionEngine) or a project-scope pick,
        // so a session/project selection cannot leak into the global
        // file. The strict section only ever holds `engine` +
        // `judgeBudgetSeconds`, so the typed render is value-faithful;
        // the global/project flows write their yaml through the targeted
        // upsert themselves and the session scope persists nothing.
      ),
      // gh-2422 three-way merge: the baseline read AT SAVE TIME (the
      // mutable [saved], kept fresh by the onUserConfigFileChanged
      // re-sync) — only the overlays above changed anything vs it, so
      // every section this session never touched keeps whatever is on
      // disk right now instead of re-rendering the boot values over
      // another REPL's mid-session edits.
      base: saved,
      // A changed project-capable section that lives in the project
      // config file is written THERE (the scope that wins at boot);
      // --global forces the global file for every section.
      projectDir: cliEnv.cwd,
      forceGlobal: parsed.forceGlobalConfig,
    );
  };

  try {
    await persistConfig();
  } on ConfigException catch (error) {
    // Issue #221 E3: an unparseable config.yaml makes the save refuse
    // loudly instead of clobbering the file with defaults. Keep running
    // with the in-memory config; the user's file stays untouched.
    stderr.writeln('warning: config not saved: $error');
  }

  Future<void> resetTerminalForShell() async {
    if (!stdin.hasTerminal) return;
    stdout.write('\x1b[?1000l\x1b[?1002l\x1b[?1003l\x1b[?1006l');
    stdout.write('\x1b[?1004l\x1b[?2004l');
    stdout.write('\x1b[?25h\x1b[?1049l');
    await stdout.flush();
    // Drain any pending terminal query/mouse responses so they don't echo
    // as garbage at the shell prompt.
    try {
      final drain = stdin.listen((_) {});
      await Future<void>.delayed(const Duration(milliseconds: 150));
      await drain.cancel();
    } on Object {
      // Nothing to drain.
    }
  }

  // Double-press Ctrl+C exit, interactive arm (issue #830): SIGINT-parity
  // teardown the TUI's ctrl+c press 2 also triggers via
  // [AgentCli.onCtrlCExitRequest] — abort-if-running bounded, session
  // resume hint, exit 130. The exit code is guaranteed: teardown steps
  // may not throw the caller into an unhandled-error death, so the whole
  // body runs under finally (the old single-press path's safety net).
  var interactiveExitStarted = false;
  Future<void> exitInteractive130() async {
    // A further Ctrl+C while graceful teardown is already running must
    // never wait behind the same stuck provider/hub again.
    if (interactiveExitStarted) exit(130);
    interactiveExitStarted = true;
    try {
      await awaitInteractiveExitBounded(() async {
        try {
          terminalIo.resetRawMode();
          stdout.writeln();
          // Restore terminal modes (mouse tracking off, alt-screen exit,
          // cursor show) BEFORE exit(130) — otherwise the shell prompt
          // inherits mouse reporting and wheel scrolls print escapes.
          await resetTerminalForShell();
          if (cli.isBusy) {
            terminalIo.fireInterrupt();
            await cli.waitForIdle();
          }
          await cli.deleteSessionIfEmpty();
          // gh-2889: a graceful interactive exit releases OUR lease
          // exactly like teardownAfterRepl — a leaked `_owner.json`
          // reads LIVE for staleAfter (~15s), so an immediate reopen
          // landed as a viewer of a dead owner (and typed into its
          // mailbox). A viewer release is a no-op on the owner's lease.
          await cli.releaseSessionLease();
          // Real stdout, not io: the TUI is being torn down by this very
          // exit — an io-routed line would land in a dead transcript. A
          // session with nothing persisted prints the honest no-op line —
          // "resume this session with ..." would point at a deleted file.
          final hint = await cli.sessionResumeHint();
          stdout.writeln(hint ?? kNothingToResumeHint);
          // gh-1455: drain through the shared chain — a bare flush here races
          // the in-flight per-line flushes and crashes the exit path.
          await drainStdoutLines();
        } finally {
          await teardownPlugins();
        }
      });
    } finally {
      exit(130);
    }
  }

  cli.onCtrlCExitRequest = () => unawaited(exitInteractive130());

  final sigintSub = ProcessSignal.sigint.watch().listen((_) {
    final wasBusy = cli.isBusy;
    switch (cli.sigintPolicy.press(
      headless: headlessPrompt != null || wireServe.wireServe,
    )) {
      case SigintAction.interruptAndStay:
        // Press 1 (issue #830): abort the in-flight run (bounded) and
        // STAY ALIVE — the next press inside the window exits. The TUI
        // gets the footer hint + idle-composer clear via the model; line
        // mode prints a dim stderr line.
        if (wasBusy) terminalIo.fireInterrupt();
        final tui = cli.tuiController;
        if (tui != null) {
          tui.armInterruptHint();
        } else {
          stderr.writeln(
            dimCtrlCExitHint(supportsAnsiEscapes: stdout.supportsAnsiEscapes),
          );
        }
      case SigintAction.exitInteractive:
        unawaited(exitInteractive130());
      case SigintAction.exitHeadless:
        // Headless graceful abort (issue #155): fire the interrupt, then
        // let the RUN settle — [AgentCli.waitForIdle] tracks the REPL's
        // settle future, which headless never starts, so the run future
        // itself is the honest wait: abort lands, the partial transcript
        // persists, the HEP writer emits `cancelled`, THEN exit 130.
        gracefulHeadlessExit(terminalIo.fireInterrupt);
    }
  });
  // Backend supervisors send SIGTERM (issue #155): route it through the
  // same graceful abort as SIGINT — partial persist + `cancelled` frame +
  // exit 130 — instead of dying mid-write. A second SIGTERM escalates
  // (graceful → forced), the usual supervisor contract. [stdout.flush]
  // matters: exit() drops the async write buffer, taking the just-written
  // `cancelled` frame with it. gh-1763: the abort names SIGTERM (never
  // masquerades as a user Ctrl+C).
  if (headlessPrompt != null) {
    ProcessSignal.sigterm.watch().listen((_) {
      if (sigtermSeen) exit(143);
      sigtermSeen = true;
      gracefulHeadlessExit(terminalIo.fireInterrupt, signal: 'SIGTERM');
    });
  }

  // `fa wire-serve` (issue #1103): headless Agent Wire Protocol v1
  // server. SIGINT/SIGTERM: both route through gracefulHeadlessExit,
  // whose fireInterrupt aborts any in-flight run and whose
  // wireServeSettle call ends the transport — runWireServe's finally
  // persists, and this branch's `exit(code)` continuation (registered
  // before gracefulHeadlessExit's) wins the race: a graceful server
  // shutdown is a success, exit 0 (143 on a second SIGTERM, the usual
  // supervisor escalation).
  if (wireServe.wireServe) {
    var sigtermSeen = false;
    final sigtermSub = ProcessSignal.sigterm.watch().listen((_) {
      if (sigtermSeen) exit(143);
      sigtermSeen = true;
      gracefulHeadlessExit(terminalIo.fireInterrupt, signal: 'SIGTERM');
    });
    final int code;
    try {
      code = await (headlessRun = runWireServeHost(
        cli: cli,
        wireServe: wireServe,
        terminalIo: terminalIo,
      ));
    } finally {
      await sigtermSub.cancel();
      await sigintSub.cancel();
      await drainStdoutLines();
      await teardownPlugins();
      logTeeFile?.closeSync();
    }
    exit(code);
  }

  if (headlessPrompt != null) {
    headlessRun = cli.runHeadless(
      attachReferences.isEmpty
          ? headlessPrompt
          // Non-image --attach files pass through as path references
          // appended to the prompt (issue #196).
          : '$headlessPrompt\n\n${attachReferences.join('\n\n')}',
      images: attachedImages,
      hep: hep,
      streamJson: streamJson,
      waitForJobs: effective.waitForJobs,
    );
    final int code;
    try {
      code = (await headlessRun)!;
    } finally {
      await sigintSub.cancel();
      await drainStdoutLines();
      await teardownPlugins();
      logTeeFile?.closeSync();
    }
    exit(code);
  }

  try {
    await cli.run();
  } finally {
    await sigintSub.cancel();
    await teardownPlugins();
    logTeeFile?.closeSync();
  }

  // dart_tui's shutdown writes the reset sequences (?25h ?1049l ?1002l etc.)
  // and flushes stdout, but on some terminals the mouse-tracking disable
  // (?1002l ?1006l) arrives too late or is lost. Write them again here with
  await resetTerminalForShell();
  exit(0);
}

/// The `/update` slash-command body (issue #1377): the same verified
/// engine path as the boot hook and `fa update` — check, download+verify,
/// swap, spawn the successor with the ORIGINAL argv (the session resume
/// flag is already in it), then exit(0) to hand it the terminal. Any
/// failure prints one line and stays alive on the current version;
/// `unsupportedPlatform` is silent here — the engine already printed the
/// restart prompt after the swap.
Future<void> _runSlashUpdate({
  required String currentVersion,
  required List<String> launchArgs,
  required void Function(String line) writeln,
}) async {
  final outcome = await applyUpdate(
    currentVersion: currentVersion,
    launchArgs: launchArgs,
  );
  switch (outcome) {
    case ApplyUpdateOutcome.applied:
      exit(0);
    case ApplyUpdateOutcome.upToDate:
      writeln('already up to date (v$currentVersion)');
    case ApplyUpdateOutcome.unsupportedPlatform:
      break;
    case ApplyUpdateOutcome.refusedDevRun:
      writeln('update unavailable for source runs');
    case _:
      writeln('update failed (${outcome.name}) — staying on v$currentVersion');
  }
}
