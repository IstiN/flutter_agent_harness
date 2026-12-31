/// Session management commands split from [AgentCli] to keep agent_cli.dart
/// under the repo's 2800-line size gate. A facade library importing
/// `agent_cli.dart`, so the extension reaches the class's public/@internal
/// surface with no other change.
library;

import 'dart:async';
import 'package:meta/meta.dart';
import 'key_status.dart';
import '../agent/agent_loop.dart';
import '../session/windowed_session_storage.dart' show WindowedSessionStorage;
import '../agent/tool_pairing.dart';
import '../compaction/newest_user_turn.dart'
    show isBoundarySummary, leadingBoundaryCluster, newestBoundarySummaries;
import '../compaction/overhead_calibration.dart';
import '../compaction/record_tag.dart' show TranscriptSeqMap;
import '../compaction/token_estimation.dart';
import '../env/execution_env.dart';
import '../exceptions.dart';
import '../model.dart';
import '../model_roles/model_roles.dart';
import '../model_roles/provider_model_binding.dart';
import '../providers/copilot_oauth.dart' show copilotChainProviderKind;
import '../session/session_record.dart';
import '../session/session_repo.dart';
import '../session_repair.dart' show SessionRepairReport, repairSessionLedgers;
import '../session/attach/file_presence_store.dart';
import '../session_retention.dart';
import 'custom_providers.dart';
import 'model_switch_coherence.dart';
import 'folder_model_state.dart';
import 'provider_flow.dart';
import '../session/session_storage.dart';
import '../session/session_tree.dart';
import 'session_tree.dart';
import '../session/session_chunk_reader.dart'
    show heavyScanGuardLines, sessionSizeIfHeavy;
import '../messaging/file_messaging_repository.dart';
import '../types.dart';
import 'prompt_templates.dart';
import 'tui_replay.dart';
import 'tui_theme.dart';

import 'agent_cli.dart';

typedef SizeBytesMtimeMs = ({int sizeBytes, int mtimeMs});
typedef IdTokens = ({String id, int tokens});
typedef ProviderModelIdBaseUrlCustomProvider = ({
  String provider,
  String modelId,
  String? baseUrl,
  String? customProvider,
});

/// The CLI wiring fields a restore mutates, captured before the first
/// mutation: a FAILED roles re-pin rolls them all back so the status bar,
/// the key state and the stream keep describing the model that actually
/// serves (gh-1000 T3).
typedef _RestoreWiring = ({
  String? customName,
  String providerKind,
  String apiKey,
  bool explicitToken,
  StreamFunction streamFunction,
});

/// Implementation members of [AgentCli] for named sessions: switching, initializing,
/// creating, loading, renaming, listing, and the empty-session cleanup.
///
/// Internal: named for the partless transition (unnamed extensions are
/// library-private and cannot cross the new library boundary).
extension AgentCliSessionCommands on AgentCli {
  Future<void> _switchSession(String name) async {
    final trimmed = name.trim();
    await deleteSessionIfEmpty();
    subagentManager.reset();
    // The status meter belongs to the session (see switchToMetadata).
    usage.reset();
    meter.reset();
    final matches = await _sessionNameMatches(trimmed);
    SessionMetadata? metadata;
    if (matches.length > 1 &&
        [
              for (final m in matches)
                if (m.cwd == env.cwd) m,
            ].length !=
            1) {
      // Ambiguous: several in this folder or none in it — ask which one
      // (the TUI wizard picker, or a numbered list in line mode). The
      // caller's flow gate buffers an answer typed AHEAD of the prompt
      // instead of dispatching it as a command.
      final options = <FlowOption>[
        for (var i = 0; i < matches.length; i++)
          (
            '$i',
            '${matches[i].cwd} — ${matches[i].id}',
            _sessionMatchDescription(matches[i]),
          ),
      ];
      final picked = await pickOption(
        "Several sessions named '$trimmed'",
        options,
      );
      if (picked == null) {
        io.writeln('session switch cancelled');
        return;
      }
      metadata = matches[int.parse(picked)];
    } else {
      metadata = _resolveSessionNameMatch(matches);
      if (matches.length > 1 && metadata != null) {
        io.writeln(
          style.dim(
            "note: ${matches.length} sessions named '$trimmed' — opened "
            'this folder\'s (${metadata.id})',
          ),
        );
      }
    }
    if (metadata != null) {
      await switchToMetadata(metadata, trimmed);
      return;
    }
    // gh-2864 (E8): an archived namesake refuses with the restore hint —
    // never a silent same-named duplicate active session.
    final archivedMatches = await _archivedNameMatches(trimmed);
    if (archivedMatches.isNotEmpty) {
      io.writeln(
        "session '$trimmed' is archived — restore it first: "
        '/unarchive-session $trimmed',
      );
      return;
    }
    // gh-1241: close the outgoing session's usage segment before the
    // switch. NO deleteSessionIfEmpty() here: the switch's own cleanup ran
    // at the top of _switchSession (BEFORE subagentManager.reset()) —
    // this create path runs AFTER the reset, when the registry handles are
    // already gone, so a session holding only a persisted subagent_registry
    // record would wrongly count as "empty" and be trashed (#332 data
    // loss). The fresh session's marker lands lazily at its first drive.
    await flushUsageLedger();
    agent.reset();
    checkpoints.clear();
    ttsr?.reset();
    final previousSession = session;
    session = await createSession(name: trimmed);
    notifyPluginSessionReady();
    syncMailboxPrefix();
    // herdr pane state (issue #1481): in-process session switch — re-report
    // the new session, never a release.
    herdrSessionSwitched();
    // Re-claim ownership for the new session (#428): free → drive,
    // live lease → viewer (no takeover ever); refused (#2138) → restore
    // the previous session, never an unleased drive.
    await reclaimAfterSwitch(previousSession);
    await printViewerBannerIfAny();
    persistedCount = 0;
    io.writeln("created session '$trimmed'");
  }

  /// The `/session <name>` disambiguation row's second line: when the
  /// session was last active.
  String _sessionMatchDescription(SessionMetadata metadata) {
    final stamp = metadata.lastUpdatedAt ?? metadata.createdAt;
    return 'last active ${stamp.toIso8601String()}';
  }

  /// Switches to an existing session by metadata (picker, /resume). Adopts
  /// the session's original working directory so the agent keeps operating
  /// in the project the session belongs to.
  ///
  /// gh-1734: every stage is attributable in fa.log — `boot_stage`
  /// switch-begin/open/walk/context/rehydrate/replay/switch-done lines
  /// name the target session, so a switch regression is attributable from
  /// the log alone (open/walk/context come from the shared session-load
  /// path). The shell stack is NOT re-booted: config, providers, MCP,
  /// plugins and the prompt stay live — only the session, its context and
  /// the transcript replay rebuild, and the skills/project-context reload
  /// runs only when the session's cwd actually differs (the live prompt
  /// already matches the session's project otherwise).
  @internal
  Future<void> switchToMetadata(SessionMetadata metadata, String label) async {
    final switchSw = Stopwatch()..start();
    void switchStage(String name) => logDiagnostic(
      'boot_stage $name ms=${switchSw.elapsedMilliseconds} '
      'sid=${metadata.id}',
    );
    logDiagnostic('boot_stage switch-begin ms=0 sid=${metadata.id}');
    await deleteSessionIfEmpty();
    // gh-1241: close the outgoing session's usage segment before the
    // switch (after the empty-cleanup: a deleted session folds nothing).
    await flushUsageLedger();
    subagentManager.reset();
    // The status meter belongs to the session: tok/cost/turn must not carry
    // the previous session's totals into the new one.
    usage.reset();
    meter.reset();
    agent.reset();
    checkpoints.clear();
    ttsr?.reset();
    // gh-1425 review (stale-abort boot-cap skip): runAbortRequested is
    // CLI-lifetime state — without this clear, an abort of the PREVIOUS
    // session's run survives the switch and `capResumedContext` (which
    // treats the flag as "a run is being aborted right now") skips the
    // boot cap, so a resumed over-window session idles above 100% until
    // the first prompt resets the flag. An abort of the previous run has
    // no meaning for the session being booted — clear it with the other
    // per-session resets (the next prompt's own reset at
    // `beginUserPrompt` is untouched).
    runAbortRequested = false;
    final cwdChanged = env.cwd != metadata.cwd;
    env.cwd = metadata.cwd;
    modes = builtInAgentModes(env.cwd, overrides: config.promptOverrides);
    currentMode = modes[currentMode.name] ?? modes['code']!;
    // Reload skills/project context for the new cwd so the system prompt
    // matches the session's project. gh-1734: a same-cwd switch keeps the
    // already-live prompt — config/providers/MCP/plugins/prompt are all
    // still in place, and re-scanning skills plus re-reading the project
    // tree for the SAME project re-pays the boot for nothing.
    if (cwdChanged) await loadAgentContext();
    final previousSession = session;
    // gh-2764 two-phase open: the switch defers the resume cap — the
    // re-claim below decides drive/viewer/refuse BEFORE any owner
    // effect on the target session.
    session = await loadSession(metadata, capResume: false);
    notifyPluginSessionReady();
    syncMailboxPrefix();
    // herdr pane state (issue #1481): in-process session switch — re-report
    // the new session, never a release.
    herdrSessionSwitched();
    // Re-claim ownership for the new session (#428): free → drive,
    // live lease → viewer (no takeover ever); refused (#2138) → restore
    // the previous session, never an unleased drive.
    await reclaimAfterSwitch(previousSession);
    await printViewerBannerIfAny();
    // gh-2764 (AC1): the deferred resume cap is an OWNER effect — after
    // the claim, never for a viewer. The deferred restore model binding
    // record (gh-2889) lands first.
    await commitRestoredModelChangeIfOwner();
    await capResumedContextIfOwner();
    // gh-1241: NO eager marker — a switch that never drives must leave the
    // resumed chain byte-untouched; the segment opens lazily at the first
    // drive ([runPrompt]).
    // Now that `session` is assigned, the registry source can read the
    // resumed session's `subagent_registry` records. Awaited (issue #332):
    // zombie rows settle before the next prompt can spawn children, and no
    // same-id spawn can race the load.
    await subagentManager.rehydrate();
    switchStage('rehydrate');
    io.writeln("switched to session '$label' [${pathBasename(metadata.cwd)}]");
    replayRestoredHistory(agent.state.messages, label);
    switchStage('replay');
    logDiagnostic(
      'boot_stage switch-done ms=${switchSw.elapsedMilliseconds} '
      'sid=${metadata.id}',
    );
  }

  /// Replays a restored session's transcript into the output so a resume
  /// doesn't look empty: compact per-message rows filling a row budget from
  /// the END (see [buildReplayEntries] — a typical session replays in full,
  /// only marathon ones truncate, and the header says so).
  /// Internal: shared across the agent_cli facade files.
  @internal
  void replayRestoredHistory(List<Message> messages, String label) {
    // Restore the composer's ↑ history from the session's user messages so
    // recall — not viewport scrolling — answers ↑ right after a resume.
    tuiController?.setInputHistory(restoredInputHistory(messages));
    if (messages.isEmpty) return;
    // Below the TUI history cap (2000 lines) so the replay never trims its
    // own head in TUI mode.
    final width = io.columns > 0 ? io.columns : 80;
    final (entries, firstIndex) = buildReplayEntries(
      messages,
      tui: useTui,
      width: width,
      dim: style.dim,
      cwd: env.cwd,
      home: config.homeDir,
    );
    final count = firstIndex > 0
        ? 'last ${messages.length - firstIndex} of ${messages.length}'
        : '${messages.length}';
    io.writeln(style.dim('─── restored session: $label ($count messages)'));
    if (useTui) {
      final notice = resumeTailNotice;
      if (notice != null) io.writeln(style.dim(notice));
    }
    for (final entry in entries) {
      for (final line in entry) {
        io.writeln(line);
      }
    }
    // The trailing rule is line-mode chrome only: in the TUI it costs a
    // glass row on resume, and the resumed window anchors at the
    // transcript region — the spare row is tail parity (issue #446
    // wave-14).
    if (!useTui) io.writeln(style.dim('─' * 20));
  }

  /// `/resume`: switches to the most recently created session across every
  /// workspace (the repo lists sessions newest-first).
  @internal
  Future<void> resumeLastSession() async {
    final sessions = await repo.list();
    if (sessions.isEmpty) {
      io.writeln('no sessions');
      return;
    }
    final latest = sessions.first;
    final current = await this.session?.getMetadata();
    // gh-1555 W1 (d3): only the name is read before the switch — open
    // windowed so an over-the-backstop ledger still /resumes (the full
    // open refuses); resolveSessionName pages back for a far name record.
    final session = await repo.open(latest, windowed: true);
    final label = await session.resolveSessionName() ?? latest.id;
    if (current?.path == latest.path) {
      io.writeln("already on the latest session '$label'");
      return;
    }
    await switchToMetadata(latest, label);
  }

  @internal
  Future<void> renameSession(String name) async {
    final trimmed = name.trim();
    final session = this.session;
    if (session == null) {
      io.writeln('no active session');
      return;
    }
    await session.appendSessionName(trimmed);
    io.writeln("renamed current session to '$trimmed'");
  }

  /// `/archive-session [name]` (gh-2864): archives the active session by
  /// default, a named one otherwise. One `session_archived` record is
  /// appended — metadata only, the transcript stays put. Archiving the
  /// ACTIVE session switches to the next non-archived session (the
  /// delete-active pattern); when none remains a fresh one is minted,
  /// exactly like `/reset` — the shell is never stranded (E1/E2).
  @internal
  Future<void> archiveSessionSlash(String rest) async {
    final trimmed = rest.trim();
    final repo = this.repo;
    final current = await session?.getMetadata();
    SessionMetadata? target;
    var isActiveTarget = false;
    if (trimmed.isEmpty) {
      if (current == null) {
        io.writeln('no active session');
        return;
      }
      target = current;
      isActiveTarget = true;
    } else {
      final matches = await _sessionNameMatches(trimmed);
      target = _resolveSessionNameMatch(matches);
      if (target == null) {
        final archived = await _archivedNameMatches(trimmed);
        if (archived.isNotEmpty) {
          io.writeln("already archived '$trimmed'");
          return;
        }
        io.writeln("no session named '$trimmed'");
        return;
      }
      isActiveTarget = current?.path == target.path;
    }
    final Session targetSession;
    try {
      targetSession = await repo.open(target, windowed: true);
    } on Object catch (error) {
      io.writeln('failed to archive: $error');
      return;
    }
    final label = await targetSession.resolveSessionName() ?? target.id;
    if (await targetSession.resolveArchived()) {
      io.writeln("already archived '$label'");
      return;
    }
    await targetSession.appendArchived(true);
    io.writeln("archived session '$label'");
    if (!isActiveTarget) return;
    // E1/E2: move off the archived session — the newest remaining
    // active one, or a fresh mint when none remains.
    final sessions = await repo.list();
    final next = sessions.where((m) => m.path != target!.path).firstOrNull;
    if (next != null) {
      final nextSession = await repo.open(next, windowed: true);
      final nextLabel = await nextSession.resolveSessionName() ?? next.id;
      await switchToMetadata(next, nextLabel);
      return;
    }
    agent.reset();
    checkpoints.clear();
    ttsr?.reset();
    imageDropUx.reset();
    final previousSession = session;
    session = await createSession();
    notifyPluginSessionReady();
    herdrSessionSwitched();
    syncMailboxPrefix();
    await reclaimAfterSwitch(previousSession);
    await printViewerBannerIfAny();
    persistedCount = 0;
    io.writeln('new session started');
  }

  /// `/unarchive-session <name>` (gh-2864): restores an archived session
  /// (appends `archived: false`). Ambiguous names refuse with the
  /// candidates; an active namesake reports the no-op (UC-5).
  @internal
  Future<void> unarchiveSessionSlash(String rest) async {
    final trimmed = rest.trim();
    final archived = await _archivedNameMatches(trimmed);
    if (archived.isEmpty) {
      final active = await _sessionNameMatches(trimmed);
      io.writeln(
        active.isEmpty
            ? "no archived session named '$trimmed'"
            : "not archived '$trimmed'",
      );
      return;
    }
    if (archived.length > 1) {
      io.writeln(
        "several archived sessions named '$trimmed' — restore one by id:",
      );
      for (final metadata in archived) {
        io.writeln('  ${metadata.id}  ${metadata.cwd}');
      }
      return;
    }
    final target = archived.single;
    final repo = this.repo;
    final targetSession = await repo.open(target, windowed: true);
    await targetSession.appendArchived(false);
    final label = await targetSession.resolveSessionName() ?? target.id;
    io.writeln("restored session '$label'");
  }

  /// `/archived-sessions` (gh-2864): the archived-only listing — the
  /// same tree renderer as `/sessions`; restore via the footer hint.
  @internal
  Future<void> archivedSessionsSlash() async {
    final repo = this.repo;
    if (repo is! JsonlSessionRepo) {
      io.writeln('archived sessions are not available on this store');
      return;
    }
    final sessions = sortSessionsCurrentFolderFirst(
      await repo.listArchived(),
      env.cwd,
    );
    if (sessions.isEmpty) {
      io.writeln('no archived sessions');
      return;
    }
    io.writeln('archived sessions:');
    for (final line in formatSessionListLines(
      buildSessionListRows(
        sessions: sessions,
        flat: false,
        names: await sessionDisplayNames(repo, sessions),
        currentSessionPath: (await session?.getMetadata())?.path,
      ),
      dim: style.dim,
    )) {
      io.writeln(line);
    }
    io.writeln(
      style.dim('restore: /unarchive-session <name> · back: /sessions'),
    );
  }

  /// The archived-only name matches (gh-2864): exact id first, then
  /// display names over the archived listing — the mirror of
  /// [_sessionNameMatches] for the restore/refusal paths.
  Future<List<SessionMetadata>> _archivedNameMatches(String name) async {
    final wanted = name.trim();
    final repo = this.repo;
    if (repo is! JsonlSessionRepo) return const [];
    final sessions = await repo.listArchived();
    for (final metadata in sessions) {
      if (metadata.id == wanted) return [metadata];
    }
    final names = await repo.sessionNamesQuick(sessions);
    return [
      for (final metadata in sessions)
        if (names[metadata.id]?.trim() == wanted) metadata,
    ];
  }

  Future<void> _listSessions() async {
    // List every session in the shared root, across workspaces, so sessions
    // created in the Fa app or in another `fa` run are visible here. The
    // current folder's sessions lead the list (issue #83). Children render
    // nested under their parent (issue #198).
    final sessions = sortSessionsCurrentFolderFirst(await repo.list(), env.cwd);
    if (sessions.isEmpty) {
      io.writeln('no sessions');
      return;
    }
    io.writeln('sessions:');
    for (final line in formatSessionListLines(
      buildSessionListRows(
        sessions: sessions,
        flat: false,
        names: await sessionDisplayNames(repo, sessions),
        currentSessionPath: (await session?.getMetadata())?.path,
      ),
      dim: style.dim,
    )) {
      io.writeln(line);
    }
    io.writeln(
      style.dim('switch: /session <name> · rename: /rename-session <name>'),
    );
    // gh-1746 Visibility: the usage footer, only when the user configured
    // a retention cap (REG-1: the cap-free listing stays byte-identical).
    final sessionsRetention = config.sessionsRetention?.retention;
    if (sessionsRetention != null && sessionsRetention.hasCap) {
      try {
        final usage = await SessionRetentionSweeper(
          fs: env,
          sessionsRoot: config.sessionRoot,
        ).usage();
        final footer = sessionUsageFooterLine(usage, sessionsRetention);
        if (footer != null) io.writeln(style.dim(footer));
      } on Object {
        // Best-effort chrome: a failed walk never fails the listing.
      }
    }
  }

  @internal
  Future<void> createNamedSession(String name) async {
    final trimmed = name.trim();
    final existing = await _findSessionByName(trimmed);
    if (existing != null) {
      io.writeln("session '$trimmed' already exists");
      return;
    }
    await deleteSessionIfEmpty();
    // gh-1241: close the outgoing session's usage segment (after the
    // empty-cleanup: a deleted session folds nothing).
    await flushUsageLedger();
    subagentManager.reset();
    agent.reset();
    checkpoints.clear();
    ttsr?.reset();
    final previousSession = session;
    session = await createSession(name: trimmed);
    notifyPluginSessionReady();
    syncMailboxPrefix();
    // herdr pane state (issue #1481): in-process session switch — re-report
    // the new session, never a release.
    herdrSessionSwitched();
    // Re-claim ownership for the new session (#428): free → drive,
    // live lease → viewer (no takeover ever); refused (#2138) → restore
    // the previous session, never an unleased drive.
    await reclaimAfterSwitch(previousSession);
    await printViewerBannerIfAny();
    // gh-1241: NO eager marker — the fresh session's segment opens lazily
    // at its first drive ([runPrompt]), keeping an idle boot byte-silent.
    persistedCount = 0;
    io.writeln("created session '$trimmed'");
  }

  /// `/sessions`: a bare command opens the TUI picker; anything else prints
  /// the session list.
  @internal
  Future<void> sessionsSlash(String rest) async {
    if (rest.isEmpty && useTui && tuiController != null) {
      await openSessionsPicker();
    } else {
      await _listSessions();
    }
  }

  /// A `/session-new`-style command requiring a name argument.
  @internal
  Future<void> namedSessionSlash(
    String rest,
    String command,
    Future<void> Function(String) action,
  ) async {
    if (rest.trim().isEmpty) {
      io.writeln('usage: /$command <name>');
    } else {
      await action(rest.trim());
    }
  }

  @internal
  Future<void> handleSessionCommand(String rest) async {
    final trimmed = rest.trim();
    if (trimmed.isEmpty) {
      final session = this.session;
      if (session == null) {
        io.writeln('no active session');
        return;
      }
      final metadata = await session.getMetadata();
      final name = await session.getSessionName();
      io.writeln('session: ${name ?? '(unnamed)'}  ${metadata.path}');
      io.writeln(style.dim('rename: /rename-session <name>'));
      return;
    }
    // Detached (see _switchSessionGated): the ambiguity picker's answer
    // must reach the pending prompt through the NEXT line dispatch.
    unawaited(_switchSessionGated(trimmed));
  }

  /// The detached switch: runs OUTSIDE the sequential line dispatch so the
  /// ambiguity picker's answer line can be routed to the pending prompt —
  /// awaiting the switch inline would deadlock the line REPL (the dispatch
  /// waits for the switch, the switch waits for the answer only the next
  /// dispatch could deliver — the reason the guided provider flows run
  /// detached too). The gate buffers input for the switch's lifetime; a
  /// second `/session` while one runs is ignored.
  Future<void> _switchSessionGated(String trimmed) {
    if (providerFlowActive) return Future<void>.value();
    providerFlowActive = true;
    return _switchSession(trimmed).whenComplete(() {
      providerFlowActive = false;
      // Lines typed DURING the switch are real input, not flow junk —
      // redispatch them after the switch (in order), never drop them:
      // `/session new` + a prompt typed right after used to lose the
      // prompt to the flow-junk clear.
      final buffered = List<String>.of(promptLineBuffer);
      promptLineBuffer.clear();
      // The switch runs outside the dispatch's prompt lifecycle: redraw
      // the idle prompt so the status meter (zeroed by the switch) shows
      // in the transcript like it did when the switch was awaited inline.
      if (!exited && !isBusy) writeIdlePrompt();
      for (final line in buffered) {
        if (line.isNotEmpty) unawaited(dispatchInput(line));
      }
    });
  }

  /// Whether nothing was ever said in the session and nothing owns it.
  @internal
  bool sessionIsEmpty() =>
      _sessionHasNoContent &&
      subagentManager.handles.isEmpty &&
      session != null;

  /// No live messages and no records persisted to disk.
  bool get _sessionHasNoContent =>
      agent.state.messages.isEmpty && persistedCount == 0;

  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> deleteEmptySessionFile() async {
    final session = this.session;
    if (session == null) return;
    try {
      final metadata = await session.getMetadata();
      // #2320: a NAMED session this process FOUND (not minted) is a
      // deliberate anchor (`fa --session X` semantics) — never litter,
      // even when this process persisted no record (the name may predate
      // this process or live in a rotated segment). A session this
      // process minted itself follows the gh-1660 litter contract: an
      // untouched one is deleted on switch/exit, name binding released
      // with the file (pinned by the agent_cli switch/exit suites).
      // Best-effort probe: a failed read keeps the file.
      final repo = this.repo;
      if (repo is JsonlSessionRepo &&
          !sessionIsHomegrown &&
          await repo.sessionNameQuick(metadata) != null) {
        return;
      }
      // gh-2864 (AC7): an ARCHIVED session is deliberate state, like a
      // named one — even an empty one, even one this process minted (the
      // archive record is the user's explicit keep). Trashing it on the
      // post-archive switch would turn the reversible hide into an
      // accidental delete.
      if (repo is JsonlSessionRepo &&
          await repo.sessionArchivedQuick(metadata)) {
        return;
      }
      await repo.delete(metadata, actor: 'cli:empty-cleanup');
      this.session = null;
      // The session scope is gone — drop it from the resolution.
      unawaited(AgentCliTools(this).rebuildToolAvailability());
    } on Object {
      // Best-effort cleanup.
    }
  }

  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<Session> initializeSession({bool deferResumeCap = false}) async {
    // gh-241 follow-up #5b: one boot line naming the setting that won —
    // the project `.fah/config.yaml` or the user file (both boot paths:
    // interactive and headless).
    final windowCap = config.contextWindowCap;
    if (windowCap != null) {
      logDiagnostic(
        'context window cap source=${config.contextWindowCapSource ?? 'user'} '
        'window=$windowCap',
      );
    }
    // gh-1746 boot hygiene: resolve the resume target FIRST, then run the
    // opt-in sessions retention sweep (AC7). The sweeper must exempt the
    // session this process is about to open: its presence row registers
    // only after the load (agent_cli `registerLivePresence`), so at sweep
    // time the resolved id is the only protection — sweeping before the
    // name scan deleted the very transcript `fa --session <id>` was about
    // to open (and any resume under `keepNamed: false`), silently
    // replacing it with a fresh empty session. Awaited (unlike the
    // header-only sweep below): it DELETES files, so it must finish before
    // this process opens a session the sweep could otherwise race. Only
    // runs when the user touched `sessions:` in the config — a
    // section-free boot stays byte-identical legacy (AC1).
    final name = config.sessionName?.trim();
    var matches = const <SessionMetadata>[];
    SessionMetadata? metadata;
    if (name != null && name.isNotEmpty) {
      matches = await _sessionNameMatches(name);
      metadata = _resolveSessionNameMatch(
        matches,
        onAmbiguous: (all) {
          // Interactive prompting is impossible this early (the input pump
          // starts after init): auto-resolve and let the TUI offer the
          // scoped picker after boot; line mode gets the printed hint.
          startupAmbiguousSessions = all;
          startupAmbiguousName = name;
        },
      );
    } else if (config.resume) {
      // `fa --resume` (issue #2083): the newest session of the launch
      // folder. Resolved BEFORE the retention sweep so the boot sweeper
      // exempts the exact session this process is about to open.
      metadata = await _latestFolderSession();
    }
    await retentionBootCheck(currentSessionId: metadata?.id);
    // gh-1660 boot hygiene: crashed/killed runs leave header-only session
    // files behind (the clean-exit `deleteSessionIfEmpty` never ran for
    // them). Fire-and-forget, best-effort — never delays the first turn.
    // The resolved target is exempt: `fa --resume` often targets a
    // header-only file (the last run crashed) that the sweep could
    // otherwise soft-delete mid-load (issue #2083).
    unawaited(_sweepHeaderOnlySessions(exemptSessionId: metadata?.id));
    if (name != null && name.isNotEmpty) {
      if (metadata != null) {
        if (matches.length > 1) {
          io.writeln(
            style.dim(
              "note: ${matches.length} sessions named '$name' — opened "
              '${metadata.id} (${metadata.cwd}); pick another with '
              '/sessions or restart with fa --session <id>',
            ),
          );
        }
        return loadSession(metadata, capResume: !deferResumeCap);
      }
      // gh-2864 (E8): the requested name belongs to an ARCHIVED session —
      // refuse with the restore hint and boot an UNNAMED fresh session
      // instead: silently minting a same-named active duplicate would
      // shadow the archived one and fork the conversation.
      if (await _archivedNameMatches(name).then((m) => m.isNotEmpty)) {
        io.writeln(
          "session '$name' is archived — restore it first: "
          '/unarchive-session $name',
        );
        return createSession();
      }
      return createSession(name: name);
    }
    if (metadata != null) {
      return loadSession(metadata, capResume: !deferResumeCap);
    }
    if (config.resume) {
      io.writeln(
        style.dim('no sessions to resume in this folder — starting a new one'),
      );
    }
    return createSession();
  }

  /// The newest session of the launch folder (`fa --resume`, issue #2083):
  /// `list(cwd:)` filters to one directory and stays newest-activity
  /// first, so the first row is the last folder session.
  Future<SessionMetadata?> _latestFolderSession() async {
    final sessions = await repo.list(cwd: env.cwd);
    return sessions.isEmpty ? null : sessions.first;
  }

  /// The boot-time header-only sweep (gh-1660): trashes one-line session
  /// files older than the grace — garbage left by crashed/killed runs the
  /// clean-exit [deleteSessionIfEmpty] never saw. Best-effort and
  /// fire-and-forget: a failed sweep leaves the files for the next boot,
  /// and the age guard (plus the live-presence-row guard inside the repo)
  /// keeps concurrently booting processes' brand-new files safe.
  static const _headerOnlySweepGrace = Duration(minutes: 10);

  Future<void> _sweepHeaderOnlySessions({String? exemptSessionId}) async {
    final repo = this.repo;
    if (repo is! JsonlSessionRepo) return;
    try {
      await repo.cleanupEmptySessions(
        olderThan: _headerOnlySweepGrace,
        exemptSessionId: exemptSessionId,
      );
    } on Object {
      // Best-effort: never let hygiene delay or fail the boot.
    }
  }

  /// The boot retention check (gh-1746): with the `sessions:` config
  /// section present, run [SessionRetentionSweeper.enforceAtBoot] — cap
  /// + `sweep: boot` deletes whole units; every outcome renders through
  /// [sessionSweepReportLines] into the boot log (fa.log, AC7) and the
  /// dim notice channel (line mode + the TUI re-print after the banner,
  /// the same surface as the roles-drop warning). Absent section (null)
  /// returns immediately: no sweep, no note, no walk (AC1). Best-effort:
  /// a failed check never fails the boot. [currentSessionId] exempts the
  /// resume target this boot resolved BEFORE sweeping — the one session
  /// the sweep must never eat (its presence row registers only after the
  /// load).
  @internal
  Future<void> retentionBootCheck({String? currentSessionId}) async {
    final sessions = config.sessionsRetention;
    if (sessions == null) return;
    try {
      final report = await SessionRetentionSweeper(
        fs: env,
        sessionsRoot: config.sessionRoot,
        retention: sessions.retention,
        presenceStore: config.presenceStore,
        currentSessionId: currentSessionId,
        // AC7: one log line per auto-deletion (+ the plan on a boot
        // apply) lands in fa.log with the other lifecycle lines.
        log: (line) => logDiagnostic('[retention] $line'),
      ).enforceAtBoot();
      final lines = sessionSweepReportLines(report);
      for (final line in lines) {
        logDiagnostic('[retention] $line');
      }
      retentionBootLines = List.unmodifiable(lines);
    } on Object catch (error) {
      logDiagnostic('[retention] boot check failed: $error');
    }
  }

  @internal
  Future<Session> createSession({String? name}) async {
    // The wake gate (see [sessionLoadsInFlight]) — same contract as
    // [loadSession]: creation resets agent state too.
    sessionLoadsInFlight++;
    try {
      final session = await _createSessionInner(name: name);
      // This process minted the session: the gh-1660 litter contract
      // (delete on untouched switch/exit) applies to it, named or not —
      // #2320 keeps only sessions the process FOUND.
      sessionIsHomegrown = true;
      return session;
    } finally {
      sessionLoadsInFlight--;
    }
  }

  Future<Session> _createSessionInner({String? name}) async {
    try {
      final session = await repo.create(
        JsonlSessionCreateOptions(
          cwd: env.cwd,
          // `agent: cli` marks the owning process — the Fa app's live badge
          // and attach view key off presence, but the metadata tells
          // sessions apart in listings (the app writes 'fa').
          metadata: {'agent': 'cli', 'model': agent.state.model.id},
        ),
      );
      if (name != null && name.isNotEmpty) {
        await session.appendSessionName(name);
      }
      return session;
    } on SessionException catch (error) {
      final fallbackRoot = '${config.homeDir ?? env.cwd}/.fah/sessions';
      if (config.sessionRoot != fallbackRoot) {
        try {
          final fallbackRepo = JsonlSessionRepo(
            fs: env,
            sessionsRoot: fallbackRoot,
            // Issue #522: the gate needs live heartbeats on any root the
            // process writes sessions into — the fallback root included.
            presenceStore: FileSessionPresenceStore(
              env: env,
              root: fallbackRoot,
            ),
            processId: config.processId,
          );
          final session = await fallbackRepo.create(
            JsonlSessionCreateOptions(
              cwd: env.cwd,
              metadata: {'agent': 'cli', 'model': agent.state.model.id},
            ),
          );
          repo = fallbackRepo;
          // Storage moved — the mailboxes move with it. Without this the
          // fabric keeps pointing at the failed root: presence/register
          // throws, and an attached app's messages land where this process
          // never looks (the silent-dead-attach bug).
          fileFabric.swap(
            FileMessagingRepository(
              env: env,
              root: '$fallbackRoot/${encodeSessionCwd(env.cwd)}/messages',
              decodeSessionCwd: decodeSessionCwd,
              homeDir: config.homeDir,
            ),
          );
          if (name != null && name.isNotEmpty) {
            await session.appendSessionName(name);
          }
          io.writeln(
            tuiWarning(
              'warning: Failed to create session under ${config.sessionRoot} (${error.message}).\n'
              'Falling back to session storage at $fallbackRoot.\n'
              'To fix permissions for shared macOS sessions, run:\n'
              '  sudo chown -R \$(whoami) ~/Library/"Group Containers"/group.dev.fa1.shared\n'
              '  chmod -R u+rwx ~/Library/"Group Containers"/group.dev.fa1.shared',
            ),
          );
          return session;
        } catch (_) {
          // Fall through to rethrow original error.
        }
      }
      rethrow;
    }
  }

  /// Every session whose id IS [name] (exact id short-circuits — ids are
  /// unique) or whose session_info name equals it, across every workspace
  /// (the exit hint prints `fa --session '<id>'` for unnamed sessions, so
  /// ids must resolve too). Several sessions can share a NAME — different
  /// project folders, or renamed twice — so callers get the full list and
  /// disambiguate (see [_resolveSessionNameMatch]). The id check is pure
  /// metadata — zero file IO; the name scan fans out through the bounded
  /// [JsonlSessionRepo.sessionNamesQuick] pool, so a 300-session store
  /// probes its files in parallel instead of per-file serial (issue
  /// #369).
  Future<List<SessionMetadata>> _sessionNameMatches(String name) async {
    final wanted = name.trim();
    final sessions = await this.repo.list();
    for (final metadata in sessions) {
      if (metadata.id == wanted) return [metadata];
    }
    final repo = this.repo;
    if (repo is! JsonlSessionRepo) {
      // Foreign repo implementation: no batch API — bounded windowed
      // scan per session (gh-1555 d4: never a full open per session, so
      // MANY over-the-backstop sessions scan in bounded memory).
      final matches = <SessionMetadata>[];
      for (final metadata in sessions) {
        final session = await repo.open(metadata, windowed: true);
        final sessionName = await session.resolveSessionName();
        if (sessionName != null && sessionName.trim() == wanted) {
          matches.add(metadata);
        }
      }
      return matches;
    }
    final names = await repo.sessionNamesQuick(sessions);
    return [
      for (final metadata in sessions)
        if (names[metadata.id]?.trim() == wanted) metadata,
    ];
  }

  /// Finds a session by display name OR exact id — the first match. Kept
  /// for the rename-conflict check ("the name is taken anywhere").
  Future<SessionMetadata?> _findSessionByName(String name) async {
    final matches = await _sessionNameMatches(name);
    return matches.isEmpty ? null : matches.first;
  }

  /// Disambiguates same-named sessions: the LAUNCH folder's session beats a
  /// namesake from another project (the "fa --session X opens the wrong
  /// folder's session" bug); a clear single local wins silently, anything
  /// else is ambiguous and [onAmbiguous] receives the full match list so
  /// the caller can offer a choice. The fallback pick is the most recently
  /// updated local (or global when the folder has none).
  SessionMetadata? _resolveSessionNameMatch(
    List<SessionMetadata> matches, {
    void Function(List<SessionMetadata> matches)? onAmbiguous,
  }) {
    if (matches.isEmpty) return null;
    if (matches.length == 1) return matches.single;
    final local = [
      for (final m in matches)
        if (m.cwd == env.cwd) m,
    ];
    if (local.length == 1) return local.single;
    onAmbiguous?.call(matches);
    final pool = local.isNotEmpty ? local : matches;
    pool.sort(
      (a, b) => (b.lastUpdatedAt ?? b.createdAt).compareTo(
        a.lastUpdatedAt ?? a.createdAt,
      ),
    );
    return pool.first;
  }

  /// Offers the startup ambiguity choice: the sessions picker scoped to
  /// the same-named matches. The current session stays the auto-resolved
  /// one; picking another switches, Esc keeps it.
  Future<void> offerStartupSessionChoice() async {
    final matches = startupAmbiguousSessions;
    final name = startupAmbiguousName;
    startupAmbiguousSessions = null;
    startupAmbiguousName = null;
    if (matches == null || name == null) return;
    lastSessionRows = await sessionPickerRows(matches);
    tuiController?.openPicker(
      'sessions',
      "Several sessions named '$name' — which one?",
      sessionPickerItems(
        lastSessionRows!,
        flat: sessionPickerFlat,
        toggle: false,
      ),
    );
  }

  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<Session> loadSession(
    SessionMetadata metadata, {
    bool capResume = true,
  }) async {
    // The wake gate (see [sessionLoadsInFlight]): no inbox/scheduled
    // wake may start a run while this load walks — the half-loaded agent
    // cannot survive an over-window guard (the goal_builder incident).
    sessionLoadsInFlight++;
    try {
      return await _loadSessionInner(metadata, capResume: capResume);
    } finally {
      sessionLoadsInFlight--;
    }
  }

  /// The session file's stat fingerprint for the warm-switch context
  /// cache (gh-1734): one `fileInfo` probe. Null when the path cannot be
  /// statted (foreign repo backends, probe failure) — no caching then;
  /// the load behaves exactly as before.
  Future<SizeBytesMtimeMs?> _sessionFileFingerprint(
    SessionMetadata metadata,
  ) async {
    try {
      final info = await env.fileInfo(metadata.path);
      final file = info.valueOrNull;
      if (file == null || file.kind != FileKind.file) return null;
      return (sizeBytes: file.size, mtimeMs: file.mtimeMs);
    } on Object {
      return null;
    }
  }

  /// The opt-in keep-latest vacuum at session open (issue #1882 AC2):
  /// with `sessions.vacuumLedgers: true`, drop the resumed session's
  /// superseded `shell_job_registry` / `subagent_registry` /
  /// `obligations_ledger` snapshots. The surgery is the SAME
  /// [repairSessionLedgers] `fa session repair` performs — MINUS the
  /// full-drop ledger types (`model_request_summary`, the trajectory
  /// blobs): a resume-time vacuum reclaims dead SNAPSHOTS only; dropping
  /// request summaries is the explicit `fa session repair` deep clean,
  /// never an automatic side effect (issue #1882 review coherence — PR1
  /// bounded those records at ≤ 20 KB, and the Request tab plus the
  /// usage-estimation basis live in them). Everything else matches the
  /// verb: newest snapshot per ledger kept, everything else byte-
  /// verbatim, pre-vacuum bytes preserved at `<path>.bak`, atomic swap.
  /// Never a silent default: the config flag is the explicit opt-in, the
  /// report lands as a dim line plus a `[vacuum]` fa.log entry. Guards:
  /// a live presence row means another instance holds the session — skip
  /// (this process registers its own row only after the load); a
  /// filesystem without the ranged-read/atomic-rename surface, or any
  /// failure, logs and leaves the file untouched. Runs before the
  /// warm-switch fingerprint so the cache keys the post-vacuum bytes.
  Future<void> _vacuumLedgersAtOpen(SessionMetadata metadata) async {
    final sessions = config.sessionsRetention;
    if (sessions == null || !sessions.vacuumLedgers) return;
    final presenceRows = await config.presenceStore?.list() ?? const {};
    if (presenceRows.containsKey(metadata.id)) {
      logDiagnostic(
        '[vacuum] skipped ${metadata.id}: another instance holds the '
        'session (live presence row)',
      );
      return;
    }
    SessionRepairReport report;
    try {
      report = await repairSessionLedgers(
        env,
        metadata.path,
        dropTypes: const {},
      );
    } on Object catch (error) {
      logDiagnostic('[vacuum] failed for ${metadata.id}: $error');
      return;
    }
    final droppedTotal = report.droppedByType.values.fold<int>(
      0,
      (a, b) => a + b,
    );
    if (droppedTotal == 0) return;
    final reclaimed = report.bytesBefore - report.bytesAfter;
    final ledgerParts = [
      for (final MapEntry(key: type, value: count)
          in report.droppedByType.entries)
        '$type ×$count',
    ].join(', ');
    final line =
        'vacuum: dropped $droppedTotal superseded ledger snapshots '
        '($ledgerParts), reclaimed $reclaimed bytes '
        '(${report.bytesBefore} → ${report.bytesAfter}); '
        'original at ${report.backupPath}';
    io.writeln(style.dim(line));
    logDiagnostic('[vacuum] $line');
  }

  /// Stores a freshly built context for the warm-switch cache only when
  /// the file did not change during the open: the fingerprint must
  /// describe exactly the bytes the context was built from, or a later
  /// warm hit could serve a stale transcript (gh-1734).
  Future<void> _rememberResumedContext(
    SessionMetadata metadata,
    SizeBytesMtimeMs? fpBefore,
    int budget,
    SessionContext built,
  ) async {
    final fpAfter = await _sessionFileFingerprint(metadata);
    if (fpBefore != null &&
        fpAfter != null &&
        fpBefore.sizeBytes == fpAfter.sizeBytes &&
        fpBefore.mtimeMs == fpAfter.mtimeMs) {
      resumedContextCache.remember(
        metadata.path,
        sizeBytes: fpAfter.sizeBytes,
        mtimeMs: fpAfter.mtimeMs,
        variant: budget,
        context: built,
      );
    }
  }

  /// gh-241 follow-up #5d (D1 — owner live test round 5): the overhead is
  /// calibrated by the OVERHEAD-DOMINATED request of the session — its
  /// first valid provider report (pre-boundary allowed; the C1 seam) —
  /// never by a tail-heavy post-boundary reply. `ratio = reported /
  /// (estimated history + estimated overhead)` conflates the two, and a
  /// reply that priced a folded tail read x0.82 where the session's first
  /// request read x0.66 (≈19,500 against ≈15,700 real at a 25k window —
  /// enough to switch the soft-window regime on at every resume).
  /// The estimate is always taken over the very request the provider
  /// priced: the anchor's context start (the file head or a boundary
  /// above it) is paged resident first (bounded: 64 block pages).
  /// `null` = nothing vouches, so the walk must not truncate on the
  /// heuristic (R1). Every applied calibration names its anchor in one
  /// log line: `resume calibration source=first|pre-boundary|post-boundary`
  /// followed by the anchor record id and `ratio=x<N>`.
  Future<OverheadCalibration?> _residentTailCalibration(Session session) async {
    final storage = session.getStorage();
    var branch = await session.getBranch();
    // A header-only session (nothing appended yet) measures nothing.
    if (branch.isEmpty) return null;
    if (storage is WindowedSessionStorage) {
      branch = await _pageTowardFirstReport(storage, session, branch);
    }
    return _calibrateFromBranch(session, branch);
  }

  /// Toward the file head — the session's FIRST report is the anchor,
  /// whatever a nearer report says. Bounded twice: 64 block pages, and a
  /// marathon keeps its newest vouchable report instead of a full open. A
  /// context nothing measures (no report below a resident boundary) ends
  /// the probe: that session is unmeasured and the walk runs under R1
  /// (only a boundary may limit it).
  Future<List<SessionRecord>> _pageTowardFirstReport(
    WindowedSessionStorage storage,
    Session session,
    List<SessionRecord> branch,
  ) async {
    for (var pages = 0; pages < 64 && storage.hasOlder; pages++) {
      if (branch.length >= _calibrationProbeMaxRecords) break;
      if (_oldestUsageReply(branch) == null && branch.any(_isContextBoundary)) {
        break;
      }
      await storage.growOlderUntil((_) => false, maxPages: 1);
      branch = await session.getBranch();
    }
    return branch;
  }

  /// The calibration a resident [branch] vouches for: the oldest report
  /// whose request opened a context (the first request of the file or of
  /// a segment after a boundary), else the resident-tail fallback
  /// ([_residentTailFallbackCalibration]).
  Future<OverheadCalibration?> _calibrateFromBranch(
    Session session,
    List<SessionRecord> branch,
  ) async {
    final oldest = _oldestUsageReply(branch);
    final oldestIndex = oldest == null ? -1 : branch.indexOf(oldest);
    if (oldest != null && _contextOpenedForPricing(branch, oldestIndex)) {
      final calibration = await _calibrationOver(session, branch, oldestIndex);
      if (calibration != null) {
        _logCalibration(
          branch.first.parentId == null ? 'first' : 'pre-boundary',
          oldest,
          calibration,
        );
        return calibration;
      }
    }
    return _residentTailFallbackCalibration(session, branch);
  }

  /// Nothing older vouches (a mid-chain tail whose oldest report has no
  /// boundary above it): fall back to the first report after the newest
  /// CLASSIC compaction — a tail-heavy price, logged as such.
  Future<OverheadCalibration?> _residentTailFallbackCalibration(
    Session session,
    List<SessionRecord> branch,
  ) async {
    final start = _newestPricingBoundaryIndex(branch);
    // gh-2237's rule, mirrored: without a boundary, an anchor is
    // vouchable only from a COMPLETE walk (the branch reaches a tree
    // root) — every anchor of a mid-chain tail priced a request whose
    // head is missing. gh-2710: a STRUCTURED fold is not such a boundary
    // (it leaves everything it does not cover visible, so the slice
    // after it is short by the whole still-visible history), so this
    // fallback now needs a classic compaction and refuses otherwise — a
    // complete branch never reaches here with a report to price.
    if (start < 0) return null;
    final calibration = await _calibrationOver(
      session,
      branch,
      null,
      from: start,
    );
    if (calibration == null) return null;
    _logCalibration(
      'post-boundary',
      _oldestUsageReply(branch.sublist(start)),
      calibration,
    );
    return calibration;
  }

  /// Index of the newest record that opens a context FOR PRICING on
  /// [branch], `-1` when there is none.
  int _newestPricingBoundaryIndex(List<SessionRecord> branch) {
    var start = -1;
    for (var i = 0; i < branch.length; i++) {
      if (_isPricingBoundary(branch[i])) start = i;
    }
    return start;
  }

  /// Whether [record] opens a context the pricing of a later report may
  /// start from: a CLASSIC compaction, which replaces the prefix it drops
  /// with its summary (gh-266 F1a), so the slice after it IS the request.
  ///
  /// gh-2710: a structured fold is not one. A hidden range replaces only
  /// the ids it names with one-line markers and a checkpoint covers only
  /// its range — every other record above the fold stays VISIBLE in the
  /// request. Pricing an anchor against the slice after such a fold
  /// dropped ~90k visible tokens from the denominator on the owner's
  /// session and clamped the ratio at `x4.00` (`resume calibration
  /// source=post-boundary anchor=2cd2164a ratio=x3.99`): every
  /// unanchored estimate after a fold then read 4x high (55k as 220k,
  /// 81k as 325 244) and drove the re-compaction storm.
  static bool _isPricingBoundary(SessionRecord record) =>
      record is CompactionRecord;

  /// Whether [record] opens a new context (every projection cuts here):
  /// a classic compaction, a structured fold or a checkpoint.
  static bool _isContextBoundary(SessionRecord record) =>
      record is CompactionRecord ||
      record is HiddenRangeRecord ||
      record is CompactCheckpointRecord;

  /// Whether the context the reply at [at] was sent with is priced in
  /// full: a CLASSIC compaction above it replaced everything the window
  /// dropped, or the branch starts at a tree root (the file head —
  /// nothing is missing above it). gh-2710: only a compaction that
  /// REPLACES the prefix can vouch for a later report — a structured
  /// fold above [at] leaves the records it does not cover visible, so the
  /// resident prefix is not the request.
  static bool _contextOpenedForPricing(List<SessionRecord> branch, int at) =>
      at > 0 &&
      (branch.first.parentId == null ||
          branch.sublist(0, at).any(_isPricingBoundary));

  /// Resident records the calibration probe may page in before it
  /// settles for the newest vouchable report (a full open is the thing
  /// the windowed resume exists to avoid).
  static const _calibrationProbeMaxRecords = 4096;

  /// Names the anchor every applied load calibration rests on.
  void _logCalibration(
    String source,
    MessageRecord? anchor,
    OverheadCalibration calibration,
  ) {
    logDiagnostic(
      'resume calibration source=$source anchor=${anchor?.id} '
      'ratio=x${calibration.ratio.toStringAsFixed(2)}',
    );
  }

  /// [deriveOverheadCalibration] over the requests from [from] up to and
  /// including the record at [to] (`null`: the branch end) — its anchor
  /// is the first valid provider report in that span, priced against the
  /// transcript the request really carried.
  ///
  /// gh-2710: that transcript is the PROJECTION of the prefix (hidden
  /// markers, checkpoint text, the classic transform) — never the raw
  /// records of the span. Records before [from] keep their place in the
  /// prefix but lose their usage anchor, so the span's own first report
  /// stays the anchor.
  Future<OverheadCalibration?> _calibrationOver(
    Session session,
    List<SessionRecord> branch,
    int? to, {
    int from = 0,
  }) async {
    final end = to == null ? branch.length : to + 1;
    final messages = await session.projectPathMessages(
      branch.sublist(0, end),
      resetUsageEntryIds: {
        for (var i = 0; i < from && i < branch.length; i++) branch[i].id,
      },
    );
    return deriveOverheadCalibration(
      messages,
      systemPrompt: agent.state.systemPrompt,
      tools: agent.state.tools,
    );
  }

  /// The OLDEST usage-bearing assistant reply on the [branch].
  static MessageRecord? _oldestUsageReply(List<SessionRecord> branch) {
    for (final entry in branch) {
      if (entry is MessageRecord && assistantUsageOf(entry.message) != null) {
        return entry;
      }
    }
    return null;
  }

  /// gh-241 follow-up #5 (F3/R3): a resumed projection that is a TAIL of
  /// the session says so — one line, on every path, measured or not, in
  /// the transcript (fa.log) and on screen; the TUI re-prints it with the
  /// restored-session replay (the boot load runs before the alternate
  /// screen). A whole-session projection prints nothing.
  /// Sets [resumeTailNotice] — the R3 line of a session whose loaded
  /// projection is a tail; the TUI replay re-prints it.
  void _reportResumeTail(
    Session session,
    List<Message> messages,
    TranscriptSeqMap? seqs,
  ) {
    final report = session.resumeWalkReport();
    if (report.droppedByBudget == 0 && !report.hasOlder) return;
    final estimate = estimateContextTokens(messages);
    final provenance = estimate.lastUsageIndex == null
        ? 'estimate'
        : 'estimate, calibrated from the provider turn '
              '${estimate.lastUsageIndex! + 1} report';
    // gh-2411 follow-up #5c (C4 — owner live test round 4): the figure
    // is overhead + the estimated loaded tail — the number the FIRST
    // REQUEST is metered at. It used to print the overhead alone (the
    // agent still held no messages: ≈15,732 against a real 18,228).
    final tokens = estimateRequestTokens(
      resetLoadedUsageAnchors(messages),
      systemPrompt: agent.state.systemPrompt,
      tools: agent.state.tools,
      calibration: agent.state.overheadCalibration,
    );
    final how = report.droppedByBudget > 0
        ? '${report.droppedByBudget} older record(s) left on disk — '
              'the context window or the newest compaction boundary bounds '
              'what loads (paged lazily)'
        : 'older history sits above the newest compaction boundary';
    final line =
        '[resume] loaded the last ${messages.length} message(s) of the '
        'session ($how; ≈$tokens tokens, $provenance)${_resumeSummaryNote(session, messages, seqs)}';
    logDiagnostic('resume tail sid=${session.cachedId} $line');
    if (!useTui) io.writeln(style.dim(line));
    resumeTailNotice = line;
  }

  Future<Session> _loadSessionInner(
    SessionMetadata metadata, {
    bool capResume = true,
  }) async {
    resumeTailNotice = null;
    final bootSw = Stopwatch()..start();
    // A loaded session was minted by another run (or an earlier flow):
    // #2320's keep-guard applies to it (see [deleteEmptySessionFile]).
    sessionIsHomegrown = false;
    // gh-968 parity: the budget must price the prompt the FIRST REQUEST
    // will carry. The messaging section joins at mailbox-prefix sync,
    // which runs after this walk in boot order — project the prefix
    // here so a resume cannot materialize one section more than the
    // live loop carried before exit (issue #1151: builtin-skills
    // metadata exhausted the record-bucket slack this race left).
    if (subagentManager.messaging != null && metadata.id.isNotEmpty) {
      assignMailboxPrefix(metadata.id);
    }
    void stage(String name) => logDiagnostic(
      'boot_stage $name ms=${bootSw.elapsedMilliseconds} sid=${metadata.id}',
    );
    // Windowed open (owner directive): the CLI resume used to parse the
    // WHOLE file — 30s boots on marathon sessions. Open from the tail and
    // page back only to the newest compaction boundary; sessions without
    // compaction degenerate to the full load, so behavior is unchanged
    // for them. Context stays byte-identical: the compaction transform
    // drops everything before the boundary anyway.
    // Issue #1882 AC2: the opt-in (`sessions.vacuumLedgers`) keep-latest
    // vacuum runs BEFORE the open — and before the fingerprint, so the
    // warm-switch cache keys the post-vacuum bytes. Best-effort: a failed
    // vacuum logs and the resume proceeds on the untouched file.
    await _vacuumLedgersAtOpen(metadata);
    // Issue #1882 AC3: no silent GB-scale operations — a resume over a
    // heavy session file says so (exact size + the hygiene escapes).
    await _reportHeavySessionScan(metadata);
    final fpBefore = await _sessionFileFingerprint(metadata);
    // The resume budget bounds how much history the walk keeps resident —
    // two different budgets legitimately build different context slices,
    // so it rides the cache key as the build variant (gh-1734).
    // gh-241 follow-up #5 (F3/R1-R2 — owner live test, round 2): the
    // budget is a MEASUREMENT or it is nothing (see [_resumeWalkPlan]).
    final session = await repo.open(metadata, windowed: true);
    stage('open');
    // `config.initialOverheadCalibration` is the test seam: a fixture
    // declares its session measured (the reset of a session switch
    // wipes the agent's copy).
    final residentCalibration = agent.state.overheadCalibration.measured
        ? agent.state.overheadCalibration
        : (await _residentTailCalibration(session) ??
              config.initialOverheadCalibration);
    final plan = _resumeWalkPlan(residentCalibration);
    _logResumeWalkPlan(metadata.id, plan);
    // The resume budget bounds the walk and rides the cache key as the
    // build variant (gh-1734): two budgets legitimately build two slices.
    final cachedContext = fpBefore == null
        ? null
        : resumedContextCache.match(
            metadata.path,
            sizeBytes: fpBefore.sizeBytes,
            mtimeMs: fpBefore.mtimeMs,
            variant: plan.budget ?? -1,
          );
    await _walkResumeBoundary(session, plan, sid: metadata.id);
    stage('walk');
    // gh-1734: a warm switch to an unchanged session reuses the built
    // context — the projection (compaction transform + per-record
    // projection + the obligations-ledger tail scan inside
    // `buildContext`) is a pure function of the file bytes, so an
    // unchanged (size, mtime) fingerprint means an identical result.
    // Cached entry, the `context` stage reports `source=cache`.
    final SessionContext context;
    if (cachedContext != null) {
      context = cachedContext;
      stage('context source=cache');
    } else {
      context = await _buildResumedContext(
        session,
        metadata,
        fpBefore,
        plan.budget,
        residentCalibration,
        stage,
      );
    }
    if (residentCalibration != null &&
        !agent.state.overheadCalibration.measured) {
      agent.state.overheadCalibration = residentCalibration;
    }
    _adoptResumedContext(session, context);
    await _seedOrphanReportLatch(metadata);
    // Issue #437: persisted-but-unconsumed steering from a crashed
    // session re-enters the queue and wakes the idle agent (E1: one
    // record, consumed once — restart-safe).
    // Issue #503: NOT awaited — the scan reads the whole session file
    // (~1.5s on a 434MB marathon) and its result only arms the idle
    // wake, so it must not sit on the boot path. Fire-and-forget: the
    // wake's 2s inbox tick picks up the populated queue when the scan
    // lands. The method catches its own errors (a broken session must
    // still boot), so an unawaited future cannot go unhandled.
    unawaited(queueRecoveredSteering(session));
    await _restoreSessionFolder(metadata);
    // The session may live in a DIFFERENT folder than the launch cwd: the
    // boot applied the launch folder's model memory, so a session opened
    // across folders landed on the wrong provider (user report: a z.ai
    // session reopened as copilot). Re-apply the session folder's saved
    // triple.
    await _applySessionFolderModelState(
      session,
      leafModel: context.model,
      deferSessionWrite: !capResume,
    );
    // gh-1425 AC3 (the resume boot cap): a resume that lands over the
    // compaction trigger is capped HERE — one forced pass at idle boot,
    // before any user message — so the meter renders a post-cap number
    // instead of idling above 100% until the first pre-flight. The
    // boundary walk above bounds residency, but a reachable boundary
    // whose kept-path projection is over the window (or a giant tail
    // record the budget trim floors at) still boots over-window.
    //
    // Ordered AFTER the gh-1000 binding restore (gh-1425 review): the
    // cap's summarizer requests must ride the session's OWN
    // provider/model binding, not the launch default — otherwise every
    // boot of a non-default-provider session bills (or 401s against) the
    // wrong endpoint before the restore lands.
    // gh-2764 two-phase open: with [capResume] false the boot cap is
    // DEFERRED to after the lease claim ([capResumedContextIfOwner]) —
    // a second opener of a driven session must stand down as a viewer
    // before any owner effect, and a viewer never caps at all.
    if (capResume) {
      await capResumedContext(session);
    } else {
      resumeCapPending = true;
    }
    return session;
  }

  /// Issue #1882 AC3: no silent GB-scale operations — a resume over a
  /// heavy session file says so (exact size + the hygiene escapes).
  Future<void> _reportHeavySessionScan(SessionMetadata metadata) async {
    final heavyScan = await sessionSizeIfHeavy(env, metadata.path);
    if (heavyScan == null) return;
    for (final line in heavyScanGuardLines(heavyScan, metadata.path)) {
      io.writeln(style.dim(line));
    }
    logDiagnostic('[heavy-scan] resume over $heavyScan bytes');
  }

  /// gh-241 follow-up #5 (F3/R1-R2 — owner live test, round 2): the
  /// budget is a MEASUREMENT or it is nothing. It used to be the
  /// heuristic (chars/token) overhead on every session, and with an
  /// over-reading heuristic the parity formula went ≤ 0 — the walk kept
  /// a one-message tail of the owner's resumed session, silently (no
  /// record, no line; 28,440 → 17,773 prompt tokens). A session the
  /// RESIDENT tail can already measure (a provider usage report after
  /// its newest boundary) gets today's budget, priced by the report
  /// (R2). An unmeasured one walks with NO budget — to the newest
  /// compaction boundary or the file head; only a boundary (durable,
  /// visible) may limit what loads (R1). The anchor the walk then
  /// surfaces is applied by [_buildResumedContext], budget included.
  ///
  /// A budget of ZERO (the window does not cover overhead + reserve even
  /// calibrated — the soft-window regime) is no budget either: the trim
  /// would floor at ONE record, whatever role it has, and drop the newest
  /// user turn from the context (gh-2411's invariant). The measured boot
  /// relief owns that residue, with the turn carried.
  ///
  /// gh-241 follow-up #5d (D2 — owner live test round 5): a measured
  /// ZERO budget is `null` too — and `null` used to walk UNBOUNDED to the
  /// file head (47–53 messages, ≈31k estimated: the raw history earlier
  /// cuts had removed), because the walk knew classic compactions only.
  /// Now an unbudgeted walk stops at the newest durable boundary — a
  /// structured checkpoint included — and cuts the window there; a
  /// measured zero with NO boundary to stop at is bounded after the walk
  /// by the parity budget floored at a tenth of the window (a larger
  /// reserve still keeps strictly less; the newest turn always loads).
  _ResumeWalkPlan _resumeWalkPlan(OverheadCalibration? residentCalibration) {
    final parityBudget = residentCalibration == null
        ? null
        : resumeParityBudget(
            effectiveContextWindow: cliEffectiveContextWindow,
            reserveTokens: effectiveCompactionSettings.reserveTokens,
            systemPrompt: agent.state.systemPrompt,
            tools: agent.state.tools,
            overheadCalibration: residentCalibration,
          );
    final calibratedOverhead = residentCalibration?.apply(
      estimateRequestOverheadTokens(
        agent.state.systemPrompt,
        agent.state.tools,
      ),
    );
    final parityFloored =
        cliEffectiveContextWindow -
        (calibratedOverhead ?? 0) -
        effectiveCompactionSettings.reserveTokens;
    final windowTenth = cliEffectiveContextWindow ~/ 10;
    return _ResumeWalkPlan(
      budget: (parityBudget ?? 0) > 0 ? parityBudget : null,
      measured: parityBudget != null,
      tightBudget: parityFloored > windowTenth ? parityFloored : windowTenth,
      ratio: residentCalibration?.ratio,
    );
  }

  /// The `resume walk … budget=…` diagnostic line (one line, the same
  /// text for every caller of [_resumeWalkPlan]).
  void _logResumeWalkPlan(String sid, _ResumeWalkPlan plan) {
    final budget = plan.budget;
    logDiagnostic(
      'resume walk sid=$sid '
      'budget=${budget ?? 'none'} '
      '${!plan.measured
          ? '(unmeasured: estimate only — the walk stops at the newest '
                'compaction boundary or checkpoint)'
          : budget == null
          ? '(zero: window below overhead + reserve — the walk stops at '
                'the newest compaction boundary or checkpoint, else at a '
                'tenth of the window)'
          : 'calibrated x${plan.ratio!.toStringAsFixed(2)} (reported)'}',
    );
  }

  /// Pages the resident window back under [plan]: to the budget, or —
  /// unbudgeted — to the newest durable boundary.
  ///
  /// A marathon WITHOUT compaction pages past the windowed residency
  /// cache — the leaf slides out and the branch would read empty (a
  /// resume that looks like a fresh session, pty_resume_equivalence
  /// AC6). Fall back to the full open: the documented degenerate path.
  ///
  /// Token budget (owner directive, issue #503 round 3): a resume needs
  /// only the tail that fits the model's context window — walking a
  /// marathon file back to the newest compaction parsed ~470MB / 11.5k
  /// records (~10s) on a session whose window holds a fraction of that.
  ///
  /// gh-968 (AC-R3): the budget is the PARITY formula — effective
  /// window minus the SAME unanchored system-prompt/tool-schema
  /// overhead the ctx meter adds, minus the ACTIVE compaction reserve.
  /// Pricing the transcript alone against the window (the old budget)
  /// let a resume materialize MORE request than the live loop carried
  /// before exit (the reported `127%/200k` footer): the meter read
  /// transcript + overhead over the window and tripped the guard /
  /// auto-compaction on a fresh resume. With the parity budget the
  /// resumed meter sits at/below window − reserve — below the
  /// compaction trigger — on every fresh resume.
  Future<void> _walkResumeBoundary(
    Session session,
    _ResumeWalkPlan plan, {
    required String sid,
  }) async {
    final budget = plan.budget;
    // gh-241 follow-up #5e (E1): a measured budget accounts for the
    // newest durable boundary's summary FIRST — page to it, capture it,
    // then bound the raw tail under budget − summary. The tail-first
    // walk met the budget before it met the boundary: the owner's
    // session opened on a raw tool result and the model answered "I see
    // no earlier conversation".
    final boundaryResident = await session.ensureCompactionBoundaryResident(
      tokenBudget: budget,
      checkpointsAreBoundaries: budget == null,
    );
    // gh-241 follow-up #5d (D2): a measured zero budget found no durable
    // boundary to stop at (the walk reached the file head) — bound the
    // tail by the window minus the calibrated overhead instead.
    if (budget == null &&
        plan.measured &&
        !session.resumeWalkReport().hasOlder) {
      await session.ensureCompactionBoundaryResident(
        tokenBudget: plan.tightBudget,
      );
    }
    if (boundaryResident) return;
    // gh-1555 W1 (d2): the walk exhausted maxPages without reaching a
    // boundary or the file head — a degenerate giant. The OLD fallback
    // re-opened FULL, which refuses outright past the gh-1073 backstop
    // (the incident's broken rescue): the marathon then could not
    // resume at all. Proceed with the tail-anchored windowed session
    // instead: the resident tail is a valid budget-truncated resume,
    // and the boot cap below owns the over-window residue.
    logDiagnostic(
      'boot_stage boundary-walk exhausted maxPages; proceeding with '
      'the tail window sid=$sid',
    );
  }

  static bool _hasResumeSummary(List<Message> messages) =>
      newestBoundarySummaries(messages).isNotEmpty;

  /// E1: does the window as it stands already hold a durable boundary —
  /// a checkpoint summary the belt recognises (`ckpt·` header), or a
  /// compaction / checkpoint record on the resident branch (a CLASSIC
  /// compaction summary has no recognizable header, and HEAD's budget
  /// walk already opens on it)? Record-level too on purpose. Read-only:
  /// neither the walk report nor the window is touched.
  static Future<bool> _windowHasDurableBoundary(
    Session session,
    List<Message> built,
  ) async =>
      _hasResumeSummary(built) ||
      (await session.getBranch()).any(
        (record) =>
            record is CompactCheckpointRecord || record is CompactionRecord,
      );

  /// E6: the newest boundary's summaries OPEN the context, oldest first
  /// — a checkpoint that rides after the tail it summarizes moves up.
  /// Same projection, so every message keeps its record alias.
  SessionContext _carryResumeSummary(SessionContext built) {
    final messages = built.messages;
    final run = newestBoundarySummaries(messages);
    if (run.isEmpty) return built;
    final first = messages.indexOf(run.first);
    if (first == 0) return built;
    final last = messages.indexOf(run.last);
    final seqs = built.recordSeqs;
    bool kept(int i) => i < first || i > last;
    int? alias(int i) =>
        seqs != null && i < seqs.headSeqs.length ? seqs.headSeqs[i] : null;
    return SessionContext(
      messages: [
        for (var i = first; i <= last; i++) messages[i],
        for (var i = 0; i < messages.length; i++)
          if (kept(i)) messages[i],
      ],
      thinkingLevel: built.thinkingLevel,
      model: built.model,
      activeToolNames: built.activeToolNames,
      recordSeqs: seqs == null
          ? null
          : TranscriptSeqMap(
              headSeqs: [
                for (var i = first; i <= last; i++) alias(i),
                for (var i = 0; i < messages.length; i++)
                  if (kept(i)) alias(i),
              ],
              index: seqs.index,
            ),
    );
  }

  static int _summaryTokens(List<Message> messages) => [
    for (final message in messages) estimateTokens(message),
  ].fold(0, (a, b) => a + b);

  /// The id of the record the request's opening summary projects from
  /// (`<untagged>` outside a tag epoch), and its tokens.
  IdTokens _resumeSummaryRef(
    List<Message> summaries,
    List<Message> messages,
    TranscriptSeqMap? seqs,
  ) {
    final at = messages.indexOf(summaries.last);
    return (
      id: seqs?.recordIdAt(at) ?? '<untagged>',
      tokens: _summaryTokens(summaries),
    );
  }

  /// The resume tail line's summary field: the record the request's
  /// opening summary projects from and its tokens, or why there is none.
  String _resumeSummaryNote(
    Session session,
    List<Message> messages,
    TranscriptSeqMap? seqs,
  ) {
    final summaries = [
      for (final message in leadingBoundaryCluster(messages))
        if (isBoundarySummary(message)) message,
    ];
    if (summaries.isNotEmpty) {
      final ref = _resumeSummaryRef(summaries, messages, seqs);
      return ' (summary=${ref.id} ≈${ref.tokens} tokens)';
    }
    final why = session.resumeWalkReport().hasOlder
        ? 'no durable boundary found'
        : 'tail reaches the file head';
    return ' (no summary: $why)';
  }

  /// Builds the resumed context and applies the late anchor (R2 — the
  /// walk surfaced a usage report the resident tail could not vouch
  /// for): a surfaced report measures the session, and a measured
  /// session carries today's budget — when the projection exceeds it,
  /// the walk's record-granular trim applies (logged like every tail),
  /// once.
  Future<SessionContext> _buildResumedContext(
    Session session,
    SessionMetadata metadata,
    SizeBytesMtimeMs? fpBefore,
    int? budget,
    OverheadCalibration? residentCalibration,
    void Function(String name) stage,
  ) async {
    var built = await session.buildContext();
    // gh-241 follow-up #5e (E1): a MEASURED budget walk that did NOT
    // reach the newest durable boundary (the tail-first walk met the
    // budget before it met the boundary: the owner's session opened on
    // a raw tool result and the model answered "I see no earlier
    // conversation") pages to that boundary — the window then opens at
    // the summary plus the raw tail after it, untrimmed by the budget
    // (it cuts oldest-first, so it took the summary before any tail
    // record; an over-window tail is the boot cap's — the valve pins
    // the summaries like the newest user turn). A window that already
    // opens at a checkpoint boundary is HEAD's, record for record —
    // one walk, one build (regression pins AC3/AC5 of the resume boot
    // cap: a second walk or build is not free, it dropped the classic
    // summary's hidden-segment index and one record).
    if (budget != null &&
        !await _windowHasDurableBoundary(session, built.messages)) {
      await session.ensureCompactionBoundaryResident(
        maxPages: 16,
        checkpointsAreBoundaries: true,
      );
      var paged = await session.buildContext();
      // No boundary within reach: HEAD's window stands — the page-in
      // is undone by the same budget walk, so the request is HEAD's
      // record for record.
      if (!await _windowHasDurableBoundary(session, paged.messages)) {
        await session.ensureCompactionBoundaryResident(
          tokenBudget: budget,
          checkpointsAreBoundaries: false,
        );
        paged = await session.buildContext();
      }
      built = paged;
    }
    if (residentCalibration != null) {
      if (!agent.state.overheadCalibration.measured) {
        agent.state.overheadCalibration = residentCalibration;
      }
    } else {
      // gh-2710: a surfaced report may price a request the walk's window
      // edge cut — the projection then holds less than the request did
      // and the ratio reads high (the x4.00 phantom). Surface it only
      // when the resident path prices a context in full.
      final surfaced = await _pricesContextInFull(session)
          ? deriveOverheadCalibration(
              built.messages,
              systemPrompt: agent.state.systemPrompt,
              tools: agent.state.tools,
            )
          : null;
      if (surfaced != null) {
        agent.state.overheadCalibration = surfaced;
        built = await _trimToSurfacedBudget(session, surfaced, built);
      }
    }
    built = _carryResumeSummary(built);
    stage('context');
    await _rememberResumedContext(metadata, fpBefore, budget ?? -1, built);
    return built;
  }

  /// Whether the resident path can price a request in full (gh-2710):
  /// the walk reached the file head, or a classic compaction opens the
  /// resident path — everything above it is replaced by its summary, so
  /// the window edge cut nothing the projection renders.
  ///
  /// A mid-chain tail whose newest fold is STRUCTURED cannot: the fold
  /// hides only what it names, and the records the window dropped are
  /// still visible in the projection — pricing a report against that
  /// short prefix is what clamped the ratio at `x4.00`.
  Future<bool> _pricesContextInFull(Session session) async {
    if (!session.resumeWalkReport().hasOlder) return true;
    final branch = await session.getBranch();
    return branch.isNotEmpty && branch.first is CompactionRecord;
  }

  /// R2's trim: the projection exceeds the budget the surfaced report
  /// prices — re-walk under that budget and rebuild when it cut.
  Future<SessionContext> _trimToSurfacedBudget(
    Session session,
    OverheadCalibration surfaced,
    SessionContext built,
  ) async {
    final calibratedBudget = resumeParityBudget(
      effectiveContextWindow: cliEffectiveContextWindow,
      reserveTokens: effectiveCompactionSettings.reserveTokens,
      systemPrompt: agent.state.systemPrompt,
      tools: agent.state.tools,
      overheadCalibration: surfaced,
    );
    final loadedTokens = estimateRequestTokens(
      built.messages,
      systemPrompt: agent.state.systemPrompt,
      tools: agent.state.tools,
      calibration: surfaced,
    );
    if (loadedTokens <= calibratedBudget) return built;
    // gh-241 follow-up #5e (E1): the summary outranks the parity trim
    // — it cuts oldest-first and would take the boundary first.
    if (_hasResumeSummary(built.messages)) return built;
    await session.ensureCompactionBoundaryResident(
      tokenBudget: calibratedBudget,
    );
    if (session.resumeWalkReport().droppedByBudget <= 0) return built;
    return session.buildContext();
  }

  /// The built context becomes the live transcript (gh-1734 cache entry
  /// included, via [_rememberResumedContext]).
  void _adoptResumedContext(Session session, SessionContext context) {
    final messages = context.messages;
    _reportResumeTail(session, messages, context.recordSeqs);
    final summaries = newestBoundarySummaries(messages);
    if (summaries.isNotEmpty) {
      final ref = _resumeSummaryRef(summaries, messages, context.recordSeqs);
      logDiagnostic(
        'resume summary sid=$logSid summary=${ref.id} '
        '≈${ref.tokens} tokens',
      );
    }
    // Loaded usage anchors are generation-time: post-compaction they
    // phantom-report the pre-compaction size (183k on a 27k branch) and
    // fire a no-op compaction on every resume. Re-anchor at chars/4.
    agent.state.messages = resetLoadedUsageAnchors(messages);
    // GOAL #2394: the tag epoch of the resumed transcript (tags appear on
    // the FIRST request after a pre-2.1 session resumes — no migration).
    agent.state.recordSeqs = context.recordSeqs;
    // GOAL #2394 (AC2): S0 described the PREVIOUS session's transcript —
    // a merged hand-over must never read it against this one.
    agent.invalidateRequestSnapshot('session resumed');
    persistedCount = messages.length;
  }

  /// gh-1449 AC6: seed the one-shot orphan-report latch from the persisted
  /// `orphan_report` records (raw scan — the windowed open drops side-leaf
  /// custom records out of getEntries, the same reason the subagent
  /// registry scans raw). A resumed session never re-reports an orphan
  /// it already reported. Best-effort: a scan failure must not break boot.
  ///
  /// lastSegmentOnly (gh-1449 rework): the scan rides the RESUME BOOT
  /// PATH, so it reads the primary segment only — orphan_report records
  /// are tail-appended during runs, and the primary is rotation-bounded
  /// (kSessionSegmentRotateBytes). A record already rotated into a
  /// `.part-NN` segment may cost one re-report after a resume — the
  /// accepted trade against the #503 whole-chain boot cost below.
  /// clear() first: the Agent instance is reused across session opens,
  /// so the latch must be strictly per-session.
  Future<void> _seedOrphanReportLatch(SessionMetadata metadata) async {
    try {
      final repo = this.repo;
      if (repo is JsonlSessionRepo) {
        final reports = await repo.readCustomRecordsOfType(metadata, {
          orphanReportRecordType,
        }, lastSegmentOnly: true);
        agent.reportedOrphanKeys
          ..clear()
          ..addAll(orphanReportKeysFromRecords(reports));
      }
    } on Object catch (error) {
      logDiagnostic('orphan_report seed failed sid=${metadata.id}: $error');
    }
  }

  /// Adopt the session's original project folder. This matters both when
  /// switching mid-run and when the CLI starts with --session: tools like
  /// bash/read/edit must operate in the session's directory, not the launch
  /// directory.
  Future<void> _restoreSessionFolder(SessionMetadata metadata) async {
    if (env.cwd == metadata.cwd) return;
    env.cwd = metadata.cwd;
    modes = builtInAgentModes(env.cwd, overrides: config.promptOverrides);
    currentMode = modes[currentMode.name] ?? modes['code']!;
    await loadAgentContext();
  }

  /// The two-phase open's other owner-half (gh-2889): the restore
  /// model-binding record stashed during the resume lands in the session
  /// ONLY after the lease claim proved this boot OWNS the session. A
  /// viewer boot appends zero bytes (gh-2764 AC3) — its pending record is
  /// simply dropped. Called right after every lease-claim point and
  /// BEFORE `capResumedContextIfOwner` (the resume's record order:
  /// `model_change` first, then any compaction records).
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> commitRestoredModelChangeIfOwner() async {
    final pending = pendingRestoreModelChange;
    pendingRestoreModelChange = null;
    final session = this.session;
    if (pending == null || session == null) return;
    if (viewer != null) return; // a viewer never writes session bytes
    await session.appendModelChange(
      provider: pending.provider,
      modelId: pending.modelId,
      baseUrl: pending.baseUrl,
      customProvider: pending.customProvider,
    );
  }

  /// Re-applies the model/provider binding the restored session ran on —
  /// the runtime twin of the boot restore in bin/fah.dart.
  ///
  /// Binding precedence (gh-1000):
  /// 1. the session's OWN leaf `model_change` when it pins an endpoint or
  ///    a saved custom-provider entry (name-pinned, never modelId-matched
  ///    — two entries can share one endpoint+modelId, AC1);
  /// 2. the per-folder model state ([loadFolderModelState]), whose
  ///    `customProvider` name pins the entry the same way;
  /// 3. nothing (a pre-gh-1000 session) — today's behavior, no binding.
  ///
  /// A pinned name that no longer resolves degrades to endpoint-keyed
  /// resolution with a one-line note (E1 — the model is kept); a pinned
  /// key that no longer resolves degrades to a named re-auth note instead
  /// of a raw 401 mid-chat (AC3/E3).
  Future<void> _applySessionFolderModelState(
    Session session, {
    ProviderModelIdBaseUrlCustomProvider? leafModel,
    bool deferSessionWrite = false,
  }) async {
    if (!config.folderModelStateApplies) return;
    // 1. The session's own name-bound leaf binding wins.
    if (await _restoreLeafPinBinding(
      session,
      leafModel: leafModel,
      deferSessionWrite: deferSessionWrite,
    )) {
      return;
    }
    // 2. The folder state.
    await _restoreFolderStateBinding(
      session,
      leafModel: leafModel,
      deferSessionWrite: deferSessionWrite,
    );
  }

  /// Restore step 1: the session's own name-bound leaf binding. Returns
  /// true when it bound (the caller stops); an unresolvable leaf provider
  /// falls through to the folder state (E1 — the model is kept).
  Future<bool> _restoreLeafPinBinding(
    Session session, {
    ProviderModelIdBaseUrlCustomProvider? leafModel,
    bool deferSessionWrite = false,
  }) async {
    if (leafModel == null ||
        (leafModel.baseUrl == null && leafModel.customProvider == null)) {
      return false;
    }
    final spec = resolveCliProviderSpec(leafModel.provider);
    if (spec == null) return false;
    await _applyRestoredModelBinding(
      session,
      // gh-2602: the leaf pin of an older build can carry the generic
      // kind too — the credential rule heals it before it binds, the
      // same way step 2 heals the folder state (the healed provider
      // lands in the session's model_change via _finishRestoreBinding).
      providerKind: _restoreChainKind(
        providerKind: spec.kind,
        baseUrl: leafModel.baseUrl,
        entry: leafModel.customProvider == null
            ? null
            : config.customProviders?.find(leafModel.customProvider!),
      ),
      modelId: leafModel.modelId,
      baseUrl: leafModel.baseUrl,
      customProviderName: leafModel.customProvider,
      deferSessionWrite: deferSessionWrite,
    );
    return true;
  }

  /// Restore step 2: the per-folder model state.
  Future<void> _restoreFolderStateBinding(
    Session session, {
    required ProviderModelIdBaseUrlCustomProvider? leafModel,
    bool deferSessionWrite = false,
  }) async {
    final state = await loadFolderModelState(
      env,
      sessionsRoot: config.sessionRoot,
      cwd: env.cwd,
    );
    if (state == null) return;
    final pin = folderStateProviderEntry(state, config.customProviders);
    if (pin.note != null) io.writeln(style.dim('note: ${pin.note}'));
    // gh-2602 AC9: a resume whose boundary-bounded walk left the
    // session's model_change OUTSIDE the resident window derives NO leaf
    // pin — the folder state wins here. The silent fallthrough was the
    // v1.0.821→v1.0.823 regression window (the poisoned state won
    // invisibly), so a tail projection with no pin says so. A fully
    // resident session with no pin never had one — the folder's per-folder
    // memory applying silently is the designed behavior.
    final walk = session.resumeWalkReport();
    if (leafModel == null &&
        agent.state.messages.isNotEmpty &&
        (walk.droppedByBudget > 0 || walk.hasOlder)) {
      io.writeln(
        style.dim(
          "note: resumed a trimmed transcript with no model pin — this "
          "folder's saved model binding applies",
        ),
      );
    }
    final restoredKind = _restoreChainKind(
      providerKind: state.providerKind,
      baseUrl: state.baseUrl,
      entry: pin.entry,
    );
    if (restoredKind != state.providerKind) {
      // gh-2602: persist the healed kind back — the folder state was the
      // re-poison vector (every boot restored the generic kind onto the
      // Copilot host and rewrote it from the unhealed fields). The state
      // file is a per-folder cache, not the stored config: healing it is
      // the convergence the restore's own 'restored ... (copilot)' line
      // announces.
      await saveFolderModelState(
        env,
        sessionsRoot: config.sessionRoot,
        cwd: env.cwd,
        providerKind: restoredKind,
        modelId: state.modelId,
        baseUrl: state.baseUrl,
        customProvider: state.customProvider,
      );
    }
    await _applyRestoredModelBinding(
      session,
      providerKind: restoredKind,
      modelId: state.modelId,
      baseUrl: state.baseUrl,
      customProviderName: pin.entry?.name,
      deferSessionWrite: deferSessionWrite,
    );
  }

  /// The provider kind a restore must serve for its persisted triple
  /// (gh-2602): the pinned entry's own `apiType` kind when one is named
  /// (the entry IS the credential's identity), judged by the Copilot
  /// credential rule — a Copilot host or `FA_KEY_COPILOT_*` key slot
  /// under a generic kind is healed to `copilot` BEFORE the binding
  /// applies. Everything else returns the persisted kind byte-identically:
  /// the restore never rewrites a kind the credential rule does not move.
  String _restoreChainKind({
    required String providerKind,
    required String? baseUrl,
    required CustomProviderEntry? entry,
  }) {
    final entryKind = entry == null
        ? null
        : resolveCliProviderSpec(entry.apiType)?.kind;
    return copilotChainProviderKind(
      entryKind ?? providerKind,
      baseUrl: baseUrl,
      apiKeyName: entry?.keyName,
    );
  }

  /// Applies one resolved restore binding: builds the model, re-pins the
  /// active custom entry (its key slot then serves the model), re-points
  /// the stream wiring (roles mode re-pins the default chain — the same
  /// wiring a live provider switch builds; the legacy path rebuilds the
  /// direct stream function), and records the binding back into the
  /// session. Best-effort: an unresolvable provider keeps the current
  /// model with a note.
  ///
  /// G3 judges only RE-APPLY restores: [_restoreBindingSatisfied]
  /// early-returns when the boot already applied this exact binding, so a
  /// boot that applied a mixed triple never reaches this gate — the G2
  /// request-build gate catches that at request time.
  Future<void> _applyRestoredModelBinding(
    Session session, {
    required String providerKind,
    required String modelId,
    required String? baseUrl,
    required String? customProviderName,
    bool deferSessionWrite = false,
  }) async {
    if (_restoreBindingSatisfied(modelId, baseUrl, customProviderName)) {
      return; // already on this binding (the boot applied it)
    }
    // The restore mutates CLI fields before the roles re-pin runs — a
    // FAILED re-pin rolls them all back (T3), so capture the originals
    // FIRST.
    final previous = _captureRestoreWiring();
    final entry = _pinnedRestoreEntry(customProviderName);
    final built = _buildRestoredModel(
      providerKind: providerKind,
      modelId: modelId,
      baseUrl: baseUrl,
      entry: entry,
    );
    if (built == null) {
      return;
    }
    // G3 restore gate (gh-178): a persisted triple that no longer forms a
    // valid binding is never applied mixed. Auto-repair keeps the
    // boot-coherent model with a loud diagnostic naming the conflicted
    // fields and the repair (OQ3: repair, not halt — the session still
    // boots, on a coherent quadruple). The resolvability is the REAL
    // verdict — normally redundant with [_buildRestoredModel]'s guard
    // (an unresolvable kind returns null above), but it keeps the
    // decision core's three-way contract honest at the wired site.
    final gate = restoreGateDecision(
      providerResolvable: resolveCliProviderSpec(providerKind) != null,
      bindingResolves: _restoreBindingResolves(providerKind, modelId, baseUrl),
      persistedModelId: modelId,
      providerName: providerKind,
      repairModelId: agent.state.model.id,
    );
    if (gate.verdict != RestoreGateVerdict.restore) {
      // `repairModelId` IS the id the session repairs/keeps to (OQ3): the
      // boot-coherent model. The refuse verdict (unresolvable provider)
      // carries none — the boot model is kept there too.
      final keptId = gate.repairModelId ?? agent.state.model.id;
      io.writeln(style.dim('note: ${gate.refusal!.message}'));
      io.writeln(
        style.dim(
          '      keeping $keptId '
          '(${agent.state.model.provider} @ ${agent.state.model.baseUrl})',
        ),
      );
      return;
    }
    final spec = resolveCliProviderSpec(built.provider)!;
    // The resolved KIND feeds the session state and the stream factory —
    // a raw name-shaped id here would throw at providerStreamFunction
    // (the crash this PR removes at boot) and persist itself back into
    // the state file via onProviderChanged (issue #772 review).
    activeCustomName = entry?.name;
    // `this.providerKind` — the method's `providerKind` parameter (the
    // persisted kind) shadows the field; the pre-partless body wrote the
    // CLI's live field (`_providerKind = spec.kind`), and the bare name
    // here re-wrote only the parameter — the restore never landed.
    this.providerKind = spec.kind;
    // gh-2660: a keyless marker entry never reads the endpoint slot — a
    // stale value under the deterministic name must not ride the restore.
    final key = (entry?.keyless ?? false)
        ? ''
        : (providerKeyFor(spec, built.baseUrl) ?? '');
    apiKey = key;
    explicitToken = false;
    if (_restoreUsesRolesChain(entry, key)) {
      final applied = _repinRolesChain(
        resolver: config.modelRolesResolver!,
        spec: spec,
        built: built,
        entry: entry,
        key: key,
        previous: previous,
      );
      if (!applied) return;
    } else {
      streamFunction = catalogStreamFunction(
        spec.kind,
        key,
        // activeCustomName was JUST assigned from entry?.name above —
        // state it explicitly (entry bind keys the entry name).
        providerName: entry?.name ?? spec.name,
      );
      agent.streamFunction = streamFunction;
    }
    if (key.isEmpty) {
      io.writeln(style.dim(_restoreKeyHint(entry, built.baseUrl)));
    } else {
      _noteKeyShadowing(entry, built.baseUrl);
    }
    await _finishRestoreBinding(
      session,
      built: built,
      entry: entry,
      deferSessionWrite: deferSessionWrite,
    );
  }

  /// Whether the CLI is already on the binding the restore would apply —
  /// the boot applied this folder's state, and a re-apply must not
  /// restart the model cache or append a duplicate `model_change`.
  bool _restoreBindingSatisfied(
    String modelId,
    String? baseUrl,
    String? customProviderName,
  ) {
    final current = agent.state.model;
    return current.id == modelId &&
        current.baseUrl == baseUrl &&
        (customProviderName == null || activeCustomName == customProviderName);
  }

  /// Whether the restore re-points the stream through the roles resolver:
  /// roles-driven boots with a resolver. A genuinely keyless endpoint (no
  /// entry key slot and nothing resolved) is excluded — roles chains
  /// cannot form there by design, so the restore keeps the legacy direct
  /// wiring, exactly as before gh-1000.
  bool _restoreUsesRolesChain(CustomProviderEntry? entry, String key) {
    if (!rolesDriven) return false;
    if (config.modelRolesResolver == null) return false;
    // gh-2660: a KEYLESS marker entry rides the roles re-pin — the pin is
    // the keyless ref (empty credential), not the plain stream the
    // no-entry legacy fallback would bind. Only an unmarked entry without
    // key or name takes the legacy branch.
    if (entry?.keyless ?? false) return true;
    return !(key.isEmpty && entry?.keyName == null);
  }

  /// The saved entry a pinned NAME resolves to. A name that no longer
  /// resolves must not unpin silently (E1, leaf-pin variant) — say so,
  /// exactly like the folder-state branch, before the endpoint-keyed
  /// fallback can bind a twin account's key.
  CustomProviderEntry? _pinnedRestoreEntry(String? customProviderName) {
    if (customProviderName == null) return null;
    final entry = config.customProviders?.find(customProviderName);
    if (entry != null) return entry;
    io.writeln(
      style.dim(
        'note: saved provider "$customProviderName" is no longer '
        'configured — resolved by endpoint (model kept)',
      ),
    );
    return null;
  }

  /// G3 (gh-178): whether the persisted `(kind, modelId, baseUrl)` triple
  /// still resolves through the ONE validating constructor. A null
  /// persisted endpoint resolves the record default first — the same
  /// resolution `buildCliDefaultModel` applies — so legacy states without
  /// a recorded baseUrl are judged on the triple they would actually bind.
  /// Unknown/private endpoints pass leniently (nothing to judge them by);
  /// canonical-endpoint dialect/family conflicts refuse.
  bool _restoreBindingResolves(
    String providerKind,
    String modelId,
    String? baseUrl,
  ) {
    final effective =
        baseUrl?.trim() ??
        resolveCliProviderSpec(providerKind)?.defaultBaseUrl ??
        '';
    if (effective.isEmpty) return true;
    try {
      ProviderModelBinding.resolve(
        providerKind: providerKind,
        modelId: modelId,
        baseUrl: effective,
        provenance: BindingProvenance.restore,
      );
      return true;
    } on ConfigException {
      return false;
    }
  }

  /// Builds the restored model with the issue-#964 authHeader precedence:
  /// the PINNED entry's own header wins — two entries can share one
  /// endpoint (the gh-1000 twin fixture), and the endpoint-first scan
  /// would otherwise bind the twin's (missing) header. Returns null (the
  /// stale note is printed) when the saved kind no longer resolves.
  Model? _buildRestoredModel({
    required String providerKind,
    required String modelId,
    required String? baseUrl,
    required CustomProviderEntry? entry,
  }) {
    try {
      return buildCliDefaultModel(
        providerKind,
        modelId: modelId,
        baseUrl: baseUrl,
        authHeader:
            entry?.authHeader ??
            authHeaderForBaseUrl(
              config.customProviders?.entries ?? const [],
              baseUrl,
            ),
        // The same precedence for the CodeMie project (issue #1941): a
        // restored CodeMie endpoint without its header bills the user's
        // DEFAULT project, not the selected one.
        projectHeader:
            entry?.project ??
            projectHeaderForBaseUrl(
              config.customProviders?.entries ?? const [],
              baseUrl,
            ),
      );
    } on ConfigException {
      io.writeln(
        style.dim(
          'note: saved model state is stale ($providerKind) — '
          'keeping ${agent.state.model.id}',
        ),
      );
      return null;
    }
  }

  /// Captures the CLI wiring fields the restore is about to mutate, so a
  /// FAILED roles re-pin can roll every one of them back (T3).
  _RestoreWiring _captureRestoreWiring() => (
    customName: activeCustomName,
    providerKind: providerKind,
    apiKey: apiKey,
    explicitToken: explicitToken,
    streamFunction: streamFunction,
  );

  /// Rolls every captured wiring field back onto the CLI (and the agent's
  /// live stream) — the model that serves keeps describing itself
  /// consistently in the status bar and the transcript.
  void _rollbackRestoreWiring(_RestoreWiring previous) {
    activeCustomName = previous.customName;
    providerKind = previous.providerKind;
    apiKey = previous.apiKey;
    explicitToken = previous.explicitToken;
    streamFunction = previous.streamFunction;
    agent.streamFunction = previous.streamFunction;
  }

  /// Roles mode: re-pin the default chain onto the restored provider —
  /// the same wiring a live `/provider` switch builds. The resolved key
  /// material is seeded under the pinned key name FIRST: a store-backed
  /// key never reaches the resolver's startup snapshot. Returns true on
  /// success; on a FAILED re-pin (`setRoleChainAtomically` validates the
  /// proposed chain BEFORE any mutation — gh-2661) rolls the chain AND
  /// the captured CLI fields back and prints the named notes — never a
  /// raw 401 on the next turn (AC3/E3).
  bool _repinRolesChain({
    required ModelRolesResolver resolver,
    required ProviderSpec spec,
    required Model built,
    required CustomProviderEntry? entry,
    required String key,
    required _RestoreWiring previous,
  }) {
    final keylessPin = entry?.keyless ?? false;
    final pinnedKeyName = keylessPin
        // gh-2660: a keyless marker entry re-pins keyless — the endpoint's
        // deterministic slot is never derived, seeded, or probed.
        ? null
        : entry?.keyName ??
              rolesKeyNameFor(spec.name, built.baseUrl) ??
              scopedKeyNameForNonDefault(spec.name, built.baseUrl);
    if (pinnedKeyName != null && key.isNotEmpty) {
      resolver.addSecret(pinnedKeyName, key);
    }
    // The resolver's default chain is captured too: a non-validation
    // throw after a partial mutation must still find the ORIGINAL chain
    // here (the atomic pin validates first; this capture is the safety
    // net for everything else).
    final previousChain =
        resolver.config.roles[defaultModelRole] ?? const <ModelRef>[];
    try {
      // gh-2661 (mechanism A): the restore re-pin resolves BEFORE any
      // mutation — a corrupt/missing pin fails the restore visibly and
      // leaves the previous chain intact (the compensating setRoleChain
      // below stays only as a safety net for non-validation throws).
      resolver.setRoleChainAtomically([
        ModelRef(
          // gh-2602: the boot restore re-pins with the credential's kind —
          // a persisted triple carrying a generic kind onto a Copilot
          // host/key slot (an older build's or the app's write) must not
          // re-enter the 401-bound shape on every boot.
          provider: copilotChainProviderKind(
            spec.name,
            baseUrl: built.baseUrl,
            apiKeyName: pinnedKeyName,
          ),
          modelId: built.id,
          baseUrl: built.baseUrl,
          contextWindow: built.contextWindow,
          maxTokens: built.maxTokens,
          apiKeyName: pinnedKeyName,
          // gh-2660: the keyless restore serves the EMPTY credential.
          keyless: keylessPin,
          // A saved entry carrying this endpoint's authHeader (issue
          // #964) must survive the restore — the roles stream serves
          // from the CHAIN entry, so a header-less ModelRef 401s even
          // though the agent state's model carries the header.
          authHeader: built.authHeader,
          // Same for the CodeMie project (issue #1941): a header-less
          // ModelRef silently re-attributes every chain request to the
          // user's DEFAULT project.
          project: built.codeMieProject,
        ),
      ]);
      resolver.applyToAgent(agent);
      streamFunction = agent.streamFunction;
      return true;
    } on ConfigException catch (error) {
      if (previousChain.isNotEmpty) {
        resolver.setRoleChain(defaultModelRole, previousChain);
      }
      _rollbackRestoreWiring(previous);
      io.writeln(style.dim('note: ${error.message}'));
      io.writeln(
        style.dim(
          'keeping ${agent.state.model.id} (${agent.state.model.provider})'
          ' — set the key, then restart this session to retry the restore',
        ),
      );
      return false;
    }
  }

  /// Completes an applied restore: invalidates the previous provider's
  /// cached model list, moves the agent onto the built model, records the
  /// binding into the session (the next restore's leaf pin) and says so.
  Future<void> _finishRestoreBinding(
    Session session, {
    required Model built,
    required CustomProviderEntry? entry,
    bool deferSessionWrite = false,
  }) async {
    // The cached model list belongs to the previous provider/endpoint.
    modelCache = const [];
    modelContextWindows = const {};
    modelMaxTokens = const {};
    modelInputModalities = const {};
    lastModelList = null;
    unawaited(refreshModelCache());
    agent.state.model = built;
    if (deferSessionWrite) {
      // gh-2889: a two-phase open may still stand down as a viewer — the
      // binding record is a SESSION WRITE and lands only after the lease
      // claim proves this boot owns the session
      // ([commitRestoredModelChangeIfOwner]).
      pendingRestoreModelChange = (
        provider: built.provider,
        modelId: built.id,
        baseUrl: built.baseUrl,
        customProvider: entry?.name,
      );
    } else {
      await session.appendModelChange(
        provider: built.provider,
        modelId: built.id,
        baseUrl: built.baseUrl,
        customProvider: entry?.name,
      );
    }
    io.writeln(
      style.dim('restored ${built.id} (${built.provider}) from this folder'),
    );
  }

  /// The re-auth note for a restore whose key did not resolve: names the
  /// provider entry (or endpoint), the expected key slot, and the fix —
  /// keys and values are never printed (AC2/E3).
  String _restoreKeyHint(CustomProviderEntry? entry, String? baseUrl) {
    // gh-2660: a keyless marker entry needs no credential — the standard
    // "no key" repair hint would send the user hunting for a slot the
    // endpoint never takes.
    if (entry?.keyless ?? false) {
      return 'keyless provider — no credential needed';
    }
    final keyName =
        entry?.keyName ??
        (baseUrl == null ? null : CustomProviderRegistry.keyNameFor(baseUrl));
    if (keyName == null) {
      return 'no key resolved — run /provider to re-authenticate';
    }
    final target = entry != null ? 'provider "${entry.name}"' : baseUrl;
    return 'no key for $target — set it with /key set $keyName <value>'
        '${entry != null ? ' (or /provider ${entry.name})' : ''}';
  }

  /// E2: when the restored key slot exists in BOTH the environment and the
  /// store with DIFFERENT values, note the provenance order (the env value
  /// is the one sent). The detection and wording are the shared
  /// [envShadowingNote] rule — the boot (bin/fah.dart) and the banner hint
  /// (key_status) use the same one.
  void _noteKeyShadowing(CustomProviderEntry? entry, String? baseUrl) {
    final keyName = entry?.keyName;
    if (keyName == null) return;
    final note = envShadowingNote(
      keyName,
      config.envVarValue?.call(keyName),
      config.secureKeys?.read(keyName),
    );
    if (note == null) return;
    io.writeln(style.dim('note: $note'));
  }

  /// The label for a startup-resumed session's replay header, or null when
  /// this run started a fresh session (no messages to replay).
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<String?> resumedSessionLabel() async {
    if (agent.state.messages.isEmpty) return null;
    final session = this.session;
    if (session == null) return null;
    return await session.getSessionName() ?? (await session.getMetadata()).id;
  }

  /// After an interactive run ends, prints the command that picks this
  /// session back up (kimi prints the resume hint on exit too). Skipped for
  /// sessions with nothing persisted yet — resuming those is pointless.
  Future<void> printSessionResumeHint() async {
    final hint = await sessionResumeHint();
    if (hint != null) io.writeln(style.dim(hint));
  }
}

/// The resume walk's budget decision (gh-241 follow-up #5/#5d): what
/// limits the resident window — a measured parity budget, or nothing
/// (the newest durable boundary does) — plus the post-walk bound for a
/// measured zero budget and the ratio the diagnostic line names.
final class _ResumeWalkPlan {
  const _ResumeWalkPlan({
    required this.budget,
    required this.measured,
    required this.tightBudget,
    required this.ratio,
  });

  /// The token budget of the walk; `null` = unbudgeted (the walk stops
  /// at the newest durable boundary).
  final int? budget;

  /// Whether a provider report priced this session at all.
  final bool measured;

  /// The post-walk bound for a measured zero budget that found no
  /// boundary: the parity budget floored at a tenth of the window.
  final int tightBudget;

  /// The calibrated overhead ratio (`null` when unmeasured).
  final double? ratio;
}
