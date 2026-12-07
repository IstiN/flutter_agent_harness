// TUI picker members of [AgentCli] — the slash-menu item builder, the
// generic picker selection/cancel routing (wizard answers, sessions,
// mode, approval, provider), and the picker openers. The picker-handler
// map and the row-state fields stay class members of `agent_cli.dart`
// (extensions cannot declare instance fields). Split out to keep that
// file under the repo's line gate.
//
// A facade library importing `agent_cli.dart`, so the extension reaches
// the class's public/@internal surface with no other change.
library;

import 'dart:async';

import 'package:meta/meta.dart';

import '../approval/approval.dart';
import '../import/foreign_session.dart';
import '../import/harness_adapter.dart';
import '../import/import_runner.dart';
import '../session/session_repo.dart';
import '../session/session_storage.dart';

import 'agent_cli.dart';
import 'session_tree.dart';
import 'slash_menu.dart';
import 'tui_helpers.dart';
import 'tui_repl.dart';
import 'tui_theme.dart';

extension AgentCliPickers on AgentCli {
  /// Internal: shared across the agent_cli facade files.
  @internal
  List<MenuItem> buildSlashMenu(String prefix) => buildSlashMenuItems(
    prefix,
    slashCommands: builtinSlashCommands,
    pluginSlashCommands: pluginSlashCommands,
    pluginSlashDescriptions: pluginSlashDescriptions,
    extSlashCommands: ext.slashCommands,
    templates: templates,
    skills: cliEnabledSkills,
  );

  /// Routes a generic TUI picker selection (sessions/mode/approval) to the
  /// same handlers the typed slash command would use — CONTAINED like the
  /// composer submit boundary (gh-1787 rework): the settings hub reachable
  /// from here launches the very same flows, this future is consumed by
  /// dart_tui's `runCmd` (which prints `Caught command exception` plus the
  /// full stack to stderr), so a throwing handler renders the clean
  /// one-line error panel instead.
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> tuiPickerSelected(String pickerId, String key) async {
    // Wizard pickers (a guided flow's multiple-choice questions) complete
    // their pending answer instead of the command handlers.
    if (_completeWizardPicker(pickerId, key)) return;
    final handler = tuiPickerHandlers[pickerId];
    if (handler == null) return;
    await runContainedSubmit(
      () => handler(key),
      (error) => io.writeln(tuiError(submitErrorPanelLine(error))),
    );
  }

  /// Completes the pending wizard-picker answer for [pickerId] (null [key]
  /// = dismissed with Esc); returns whether a wizard was waiting.
  bool _completeWizardPicker(String pickerId, String? key) {
    final wizard = wizardPickerAnswer;
    if (wizard == null) return false;
    return _finishWizardPicker(pickerId, key, wizard);
  }

  /// Resolves a waiting wizard picker and clears the pending answer;
  /// returns whether [pickerId] is a wizard picker.
  bool _finishWizardPicker(
    String pickerId,
    String? key,
    Completer<String?> wizard,
  ) {
    if (!pickerId.startsWith('wizard:')) return false;
    _resolveWizard(wizard, key);
    return true;
  }

  /// Completes [wizard] (defensively no-op when already completed) and
  /// clears the pending answer.
  void _resolveWizard(Completer<String?> wizard, String? key) {
    if (!wizard.isCompleted) wizard.complete(key);
    wizardPickerAnswer = null;
  }

  /// A sessions-picker selection (issue #198): `flat`/`tree` flips the
  /// view and reopens; `r<index>` resolves through the most recent
  /// picker's row list.
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> tuiPickSession(String key) async {
    if (key == 'flat' || key == 'tree') {
      sessionPickerFlat = key == 'flat';
      return openSessionsPicker();
    }
    if (!key.startsWith('r')) return;
    final rows = lastSessionRows;
    final row = rows == null
        ? null
        : listItemAt(rows, int.tryParse(key.substring(1)) ?? -1);
    if (row == null) return;
    final metadata = row.metadata;
    try {
      // gh-1555 W1 (d1 — the incident's exact failure path): the picker
      // needs only the session NAME before the switch; open windowed so
      // a ledger past the gh-1073 full-open backstop still picks (the
      // default full open refuses outright). resolveSessionName pages
      // older chunks when the name record sits outside the resident
      // tail, matching what the old full open could see.
      final session = await repo.open(metadata, windowed: true);
      final label = await session.resolveSessionName() ?? metadata.id;
      await switchToMetadata(metadata, label);
    } on Object catch (error) {
      // Never let a broken session file kill the TUI through the picker's
      // Cmd — report inline instead.
      io.writeln(
        keyStatusView.errorLine(
          'failed to open session ${metadata.id}: $error',
          agent.state.model.baseUrl,
        ),
      );
    }
  }

  /// A provider-picker selection: `custom` starts the guided flow,
  /// `saved:<name>` opens a saved provider's edit/delete picker,
  /// `ext:<name>:<id>` runs that extension's provider flow (AC5; namespaced
  /// keys can never shadow the bare core ids), anything else is a catalog
  /// provider name.
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> tuiPickProvider(String key) async {
    if (key == 'add') return openAddProviderPicker();
    if (key.startsWith('saved:')) return _tuiPickSavedProviderEdit(key);
    await _tuiPickExtOrCatalog(key);
  }

  /// An `ext:<name>:<id>` key runs that extension's provider flow (AC5;
  /// namespaced keys can never shadow the bare core ids).
  Future<void> _tuiPickExtOrCatalog(String key) async {
    if (key.startsWith('ext:')) return startExtProviderFlow(key);
    await _tuiPickCatalogOrSaved(key);
  }

  /// A `saved:<name>` selection from the provider picker opens the edit/delete
  /// sub-picker for the matching saved provider.
  Future<void> _tuiPickSavedProviderEdit(String key) async {
    final name = key.substring('saved:'.length);
    final entry = config.customProviders?.find(name);
    if (entry != null) providerEditOrDelete(entry);
  }

  /// A non-`custom` provider-picker selection: a saved entry or a catalog
  /// provider name.
  Future<void> _tuiPickCatalogOrSaved(String key) async {
    if (key.startsWith('saved:')) {
      await _tuiPickSavedProvider(key.substring('saved:'.length));
      return;
    }
    await handleProviderCommand(key);
  }

  /// A `saved:<name>` provider-picker selection restores the saved custom
  /// provider when it still exists.
  Future<void> _tuiPickSavedProvider(String name) async {
    final entry = config.customProviders?.find(name);
    if (entry != null) await switchToSavedProvider(entry);
  }

  /// A generic picker dismissed with Esc: wizard pickers resolve their
  /// pending answer as cancelled (the flow then aborts cleanly).
  /// Internal: shared across the agent_cli facade files.
  @internal
  void tuiPickerCancelled(String pickerId) {
    _completeWizardPicker(pickerId, null);
  }

  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> openSessionsPicker() async {
    final List<SessionMetadata> sessions;
    try {
      // List every session in the shared root, across all workspaces, so a
      // session created in the Fa app or in another `fa` run is reachable.
      // The current folder's sessions lead the list (issue #83).
      sessions = sortSessionsCurrentFolderFirst(await repo.list(), env.cwd);
    } on Object catch (error) {
      // A failing store must surface as an inline error, never kill the TUI
      // (a Cmd exception in dart_tui terminates the whole program silently).
      io.writeln(
        keyStatusView.errorLine(
          'failed to list sessions: $error',
          agent.state.model.baseUrl,
        ),
      );
      return;
    }
    lastSessionRows = await sessionPickerRows(sessions);
    tuiController?.openPicker(
      'sessions',
      'Sessions',
      // The view toggle rides the first item (issue #198 open question:
      // remembered per run, not persisted).
      sessionPickerItems(lastSessionRows!, flat: sessionPickerFlat),
    );
    // For the picker tests: the items the picker opened with.
    sessionPickerItemsForTest = sessionPickerItems(
      lastSessionRows!,
      flat: sessionPickerFlat,
    );
  }

  /// Tree-grouped picker rows (children nested under their parent, issue
  /// #198), or the flat single-level rows while toggled.
  @internal
  Future<List<SessionListRow>> sessionPickerRows(
    List<SessionMetadata> sessions,
  ) async {
    return buildSessionListRows(
      sessions: sessions,
      flat: sessionPickerFlat,
      names: await sessionDisplayNames(repo, sessions),
      currentSessionPath: (await session?.getMetadata())?.path,
    );
  }

  /// Last non-empty path segment, with a fallback for the filesystem root.
  @internal
  String pathBasename(String path) {
    final parts = path.split('/').where((s) => s.isNotEmpty).toList();
    return parts.isEmpty ? path : parts.last;
  }

  @internal
  void openModePicker() {
    final items = [
      for (final name in modes.keys.toList()..sort())
        MenuItem(
          key: name,
          label: name,
          description: name == currentMode.name ? '(current)' : '',
        ),
    ];
    tuiController?.openPicker('mode', 'Select mode', items);
  }

  @internal
  void openApprovalPicker() {
    tuiController?.openPicker(
      'approval',
      'Approval mode',
      approvalPickerItems(),
    );
  }

  /// The bare `/approval` picker rows: one per approval mode, the active
  /// mode's description carrying the ` (current)` marker.
  List<MenuItem> approvalPickerItems() {
    const descriptions = {
      'always-ask': 'prompt before every write/exec tool call',
      'write': 'auto-approve writes, prompt for exec',
      'yolo': 'auto-approve everything (critical bash still prompts)',
      'autopilot':
          'auto-approve everything, never asks — for runs without a user',
    };
    return [
      for (final mode in ApprovalMode.values)
        MenuItem(
          key: mode.label,
          label: mode.label,
          description:
              '${descriptions[mode.label] ?? ''}'
              '${mode == approval.mode ? ' (current)' : ''}',
        ),
    ];
  }

  /// Test seam over [approvalPickerItems] (gh-1204): the visual leg caught a
  /// red here; this cheap dart-test seam pins the marker contract without a
  /// PTY.
  @visibleForTesting
  List<MenuItem> approvalPickerItemsForTest() => approvalPickerItems();

  // ---- /import (issue #1562) ----

  /// `/import`: the TUI import flow — harness picker, then the
  /// session-search picker. Line mode points at the headless CLI form.
  @internal
  Future<void> handleImportCommand(String rest) async {
    if (tuiController == null) {
      io.writeln(
        '/import opens the interactive import picker. Headless equivalent: '
        '`fa import --harness=<omp|claude> (--all | --session=<id>)`.',
      );
      return;
    }
    openImportHarnessPicker();
  }

  /// Step 1 of the flow (GOAL UX contract): the harness picker — four
  /// entries, type-to-filter free, Esc cancels with zero writes.
  /// Internal: shared across the agent_cli facade files.
  @internal
  void openImportHarnessPicker() {
    // Rows derive from the import layer's single registry (same order)
    // so the TUI surface cannot drift from the CLI validation set.
    final items = [
      for (final harness in importHarnessRegistry)
        MenuItem(
          key: harness.id,
          label: harness.id,
          description: harness.description,
        ),
    ];
    importHarnessItemsForTest = items;
    tuiController?.openPicker('import-harness', 'Import sessions', items);
  }

  /// Step 2: discover the current folder's foreign sessions and open the
  /// session-search picker (rows carry title + first/last previews; typing
  /// keyword-searches CONTENT through the host rebuild callback, GOAL
  /// F10/F11).
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> tuiPickImportHarness(String key) async {
    if (!implementedHarnesses.contains(key)) {
      io.writeln(
        'import: "$key" is pending its format discovery spike — '
        'not importable yet.',
      );
      return;
    }
    final adapter = adapterFor(key);
    if (adapter == null) return;
    final discovered = await _discoverHarnessSessions(adapter);
    if (discovered == null) return;
    if (discovered.isEmpty) {
      io.writeln('import: no ${adapter.id} sessions found for ${env.cwd}');
      return;
    }
    importHarness = key;
    importSummaries = await _describeHarnessSessions(adapter, discovered);
    tuiController?.openPicker(
      'import-sessions',
      'Import from ${adapter.id}',
      importSessionMenuItems(''),
    );
  }

  /// Discovers the harness's sessions under the configured home; null
  /// when the store is absent or unreadable (already reported).
  Future<List<ForeignSessionSummary>?> _discoverHarnessSessions(
    HarnessAdapter adapter,
  ) async {
    try {
      return await adapter.discover(
        fs: env,
        cwd: env.cwd,
        homeDir: config.homeDir ?? '',
        tempDir: '',
        limits: const ImportLimits(),
      );
    } on ForeignStoreAbsent catch (error) {
      io.writeln(
        keyStatusView.errorLine(
          'import: no ${adapter.id} store at ${error.root}',
          agent.state.model.baseUrl,
        ),
      );
    } on ForeignFileError catch (error) {
      io.writeln(
        keyStatusView.errorLine(
          'import: ${error.message}',
          agent.state.model.baseUrl,
        ),
      );
    }
    return null;
  }

  /// Previews + the bounded keyword index (one read-only streamed pass
  /// per session; a failing file degrades to a headerless row).
  Future<List<ForeignSessionSummary>> _describeHarnessSessions(
    HarnessAdapter adapter,
    List<ForeignSessionSummary> discovered,
  ) async {
    final described = <ForeignSessionSummary>[];
    for (final summary in discovered) {
      try {
        described.add(
          await describeForeignSession(
            adapter: adapter,
            fs: env,
            summary: summary,
            limits: const ImportLimits(),
            homeDir: config.homeDir ?? '',
          ),
        );
      } on Object {
        described.add(summary);
      }
    }
    return described;
  }

  /// The picker rows: `All (<n> sessions)` first, then one row per
  /// session — selection keys carry the source id so a filtered view's
  /// selection still resolves.
  /// Internal: shared across the agent_cli facade files.
  @internal
  List<MenuItem> importSessionMenuItems(String filter) {
    final rows = _importRowsFor(filter);
    return [
      MenuItem(
        key: 'all',
        label: 'All (${importSummaries.length} sessions)',
        description: 'import every discovered ${importHarness ?? ''} session',
      ),
      for (final summary in rows)
        MenuItem(
          key: 'i:${summary.sourceId}',
          label: summary.title.isNotEmpty ? summary.title : summary.sourceId,
          description:
              'first: ${summary.firstPreview} · last: ${summary.lastPreview}',
        ),
    ];
  }

  /// The host-callback rebuild the import-sessions picker filters through
  /// (the models-picker mechanism, GOAL F10): keyword search over title +
  /// bounded message text, recency order when the query is empty.
  /// Internal: shared across the agent_cli facade files.
  @internal
  List<MenuItem> buildImportSessionMenu(String filter) =>
      importSessionMenuItems(filter);

  List<ForeignSessionSummary> _importRowsFor(String filter) {
    final query = filter.trim().toLowerCase();
    if (query.isEmpty) return importSummaries;
    return [
      for (final summary in importSummaries)
        if (summary.title.toLowerCase().contains(query) ||
            summary.searchText.toLowerCase().contains(query))
          summary,
    ];
  }

  /// Step 3: import the selection — one session or every discovered one —
  /// through the same runner the CLI uses; per-session progress lines in
  /// the shared summary format. Esc never reaches here (zero writes).
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> tuiPickImportSession(String key) async {
    final harness = importHarness;
    final adapter = harness == null ? null : adapterFor(harness);
    final store = repo;
    if (adapter == null || store is! JsonlSessionRepo) {
      // A non-Jsonl store cannot import — observable dead end, never a
      // silent no-op after the user picked a harness and a session.
      io.writeln('import: this session store does not support import');
      return;
    }
    final selected = key == 'all'
        ? importSummaries
        : importSummaries.where((s) => s.sourceId == key.substring(2));
    for (final summary in selected) {
      try {
        final result = await runImport(
          adapter: adapter,
          fs: env,
          repo: store,
          cwd: env.cwd,
          selector: ImportSelector.one(summary.sourceId),
          limits: const ImportLimits(),
          homeDir: config.homeDir ?? '',
          tempDir: '',
          onLine: io.writeln,
        );
        if (result.exitCode != 0 && result.lines.isEmpty) {
          io.writeln('import: failed (${result.exitCode})');
        }
      } on Object catch (error) {
        io.writeln(
          keyStatusView.errorLine(
            'import ${summary.sourceId} failed: $error',
            agent.state.model.baseUrl,
          ),
        );
      }
    }
  }
}
