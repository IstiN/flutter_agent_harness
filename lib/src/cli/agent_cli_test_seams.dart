// The AgentCli test seams, split out of `agent_cli.dart` to keep that
// file under the repo's 2800-line size gate (gh-2472 rework: the PR's
// seam additions pushed it to 2806) — a facade library importing
// `agent_cli.dart`; the seams stay `@visibleForTesting`-annotated public
// surface while every barrel importer sees them.
//
// The two captured-picker-items FIELDS (`sessionPickerItemsForTest`,
// `importHarnessItemsForTest`) stay on the class body in agent_cli.dart:
// an extension cannot declare instance fields.
library;

import 'dart:async';

import 'package:meta/meta.dart';

import '../session_deadline.dart';
import '../session/session_repo.dart';
import '../session/session_tree.dart' show Session;
import '../task/subagent_manager.dart' show SubagentManager;
import 'agent_cli.dart';
import 'custom_providers.dart' show CustomProviderEntry;
import '../model_roles/providers_queue.dart' show ProviderQueueEntry;
import 'tui_repl.dart' show MenuItem;

typedef StringStringPair = (String, String);

/// The `@visibleForTesting` seam surface over [AgentCli]: test-only
/// forwarders that drive the private model/provider/session pickers,
/// builders and stores the same way the live TUI paths do.
extension AgentCliTestSeams on AgentCli {
  /// Test seam driving the TUI model-menu builder in line mode: the same
  /// `buildModelMenu` the TUI's model picker renders. [width] is the
  /// terminal width the table lays its columns out for (80 = the headless
  /// default).
  @visibleForTesting
  List<MenuItem> buildModelMenuForTest(String filter, {int width = 80}) =>
      buildModelMenu(filter, width);

  /// The deduped `(provider, modelId)` pair list the picker is built
  /// from. Exposed for tests so cross-provider invariants (catalog
  /// fallback chains, dedup with the saved entry's modelId) can be
  /// asserted without driving the TUI two-step picker.
  @visibleForTesting
  List<StringStringPair> crossProviderCandidatesForTest([String filter = '']) =>
      crossProviderCandidates(filter);

  /// Test seam for the TUI's model-menu selection: routes `@<provider>`
  /// (the two-step pick's provider row) and `provider|model` keys the same
  /// way the live picker does.
  @visibleForTesting
  Future<void> tuiSelectModelForTest(String key) => tuiSelectModel(key);

  /// Test seam for the TUI provider-picker selection: routes `add`,
  /// `saved:<name>`, `ext:<name>:<id>`, and catalog keys exactly like the
  /// live picker (`tuiPickProvider`).
  @visibleForTesting
  Future<void> tuiPickProviderForTest(String key) => tuiPickProvider(key);

  /// Test seam for the private `/model` memory write path: records
  /// [modelId] into the active saved entry (no-op without one), the same
  /// thing a real `/model` switch does while a custom provider is active.
  @visibleForTesting
  void recordCustomModelForTest(String modelId) {
    unawaited(recordCustomModel(modelId));
  }

  /// Test seam driving [switchModel] with a RAW model id — no router
  /// resolution, the shape an unresolved caller would hand it. Pins the G1
  /// backstop refusal (gh-1788): a cross-provider reference that reaches
  /// the same-provider reuse path is refused loudly, state untouched.
  @visibleForTesting
  Future<void> switchModelUnresolvedForTest(String modelId) =>
      switchModel(modelId);

  /// Test seam driving the TUI picker's Edit action in line mode: opens
  /// the prefilled edit wizard for [entry] (or the active provider when
  /// null), the same `startProviderEditWizard` the picker calls.
  @visibleForTesting
  void startProviderEditWizardForTest(CustomProviderEntry? entry) =>
      startProviderEditWizard(entry);

  /// The rows of the "Add provider" preset picker — the test asserts every
  /// catalog provider with a typed `/provider <name>` flow is listed
  /// (Copilot shipped missing: the list is hand-maintained).
  @visibleForTesting
  List<MenuItem> addProviderItemsForTest() => addProviderItems();

  /// The deliberate picker exclusions (provider name → reason) — with
  /// [addProviderItemsForTest] the test asserts the catalog is exactly
  /// presets ∪ exclusions.
  @visibleForTesting
  Map<String, String> addProviderExclusionsForTest() => addProviderExclusions;

  /// Test seam firing one heartbeat tick (issue #383) — the same path the
  /// cadence timer drives, without waiting real minutes in tests.
  @visibleForTesting
  void heartbeatTickForTest() => subagentHeartbeat.tick();

  /// Test seam exposing the subagent registry — the heartbeat tests plant
  /// running children without driving a real spawn.
  @visibleForTesting
  SubagentManager get subagentManagerForTest => subagentManager;

  /// The preset names with a routing handler — the test asserts
  /// presets == handlers (a preset row without a handler is a dead menu
  /// entry: the picker closes and nothing happens — the live Copilot bug).
  @visibleForTesting
  Set<String> addProviderHandlerKeysForTest() =>
      addProviderHandlers.keys.toSet();

  /// Test seam routing an "Add provider" picker selection in line mode.
  @visibleForTesting
  Future<void> tuiPickAddProviderForTest(String key) => tuiPickAddProvider(key);

  /// Test seam: the picker-id → handler dispatch map's keys. A picker id
  /// opened by `openPicker` without an entry here is a dead menu entry
  /// (selection routes to `null?.call()` — the picker closes and nothing
  /// happens), so the dispatch test asserts the id set exactly.
  @visibleForTesting
  Set<String> pickerHandlerKeysForTest() => tuiPickerHandlers.keys.toSet();

  /// Test seam routing a wizard-picker selection through the live TUI
  /// dispatch (`tuiPickerSelected`): completes the pending `pickOption`
  /// answer the way a real picker row does — the settings flows'
  /// multiple-choice steps in tests (gh-1787).
  @visibleForTesting
  Future<void> tuiWizardPickForTest(String pickerId, String key) =>
      tuiPickerSelected(pickerId, key);

  /// Test seam: opens the sessions picker (building its rows) without a
  /// TUI; the built items land in [sessionPickerItemsForTest].
  @visibleForTesting
  Future<void> openSessionsPickerForTest() => openSessionsPicker();

  /// Test seam: builds the real slash-menu completion items for [prefix]
  /// (commands, templates, skills) without a TUI.
  @visibleForTesting
  List<MenuItem> slashMenuForTest(String prefix) => buildSlashMenu(prefix);

  /// Test seam for the queue secret snapshot (gh-1781 review r1): the
  /// exact map the quota-feed rebind and the `/providers queue` edit
  /// reload resolve — pins the boot/rebuild parity (the rotation stack,
  /// `NAME_2`/`NAME_3` …, must ride the rebuild's env view exactly like
  /// the boot's [collectQueueSecrets] sweep saw it).
  @visibleForTesting
  Map<String, String> queueSecretsForTest(List<ProviderQueueEntry> entries) =>
      queueSecrets(entries);

  /// Test seam routing a sessions-picker selection in line mode.
  @visibleForTesting
  Future<void> tuiPickSessionForTest(String key) => tuiPickSession(key);

  /// Test seam: opens the /import harness picker; the items it opened with
  /// land in [importHarnessItemsForTest] (the sessionPickerItemsForTest
  /// pattern).
  @visibleForTesting
  Future<void> openImportHarnessPickerForTest() async {
    openImportHarnessPicker();
  }

  /// Test seam: routes an import-harness-picker selection.
  @visibleForTesting
  Future<void> tuiPickImportHarnessForTest(String key) =>
      tuiPickImportHarness(key);

  /// Test seam: builds the import-sessions picker rows for [filter]
  /// without a TUI (keyword search over title + indexed content).
  @visibleForTesting
  List<MenuItem> importSessionMenuForTest(String filter) =>
      importSessionMenuItems(filter);

  /// Test seam: routes an import-sessions-picker selection.
  @visibleForTesting
  Future<void> tuiPickImportSessionForTest(String key) =>
      tuiPickImportSession(key);

  /// Test seam: swaps the active session so command paths can be driven
  /// over a session shape the real repo never produces (e.g. empty
  /// metadata path — the usage-ledger command guards).
  @visibleForTesting
  set sessionForTest(Session? session) => this.session = session;

  /// Test seam: the active session (null before the first drive) — the
  /// gh-1589 seal tests assert `isSealed` on it after both exit paths
  /// (headless `runHeadless`, REPL teardown).
  @visibleForTesting
  Session? get sessionForTest => session;

  /// Test seam: swaps the session repo so CLI paths can be driven over a
  /// store shape the real repo never produces — gh-1555's incident-shape
  /// fixture refuses every FULL open (what a ledger past the gh-1073 2 GiB
  /// backstop does) so the windowed-everywhere migration is provable
  /// without a giant on-disk fixture.
  @visibleForTesting
  set repoForTest(SessionRepo repo) => this.repo = repo;

  /// Session-correlation env vars injected into bash tool executions (see
  /// [SessionVarsExecutionEnv]). Read live per exec: the session is created
  /// after tool wiring, and `/provider`/`/model` switches must show up in
  /// later commands. Never secret values — ids, paths, kinds, model ids.
  /// Test seam: the session-correlation env vars a bash exec would see
  /// right now (gh-1556 wiring asserts the deadline var's live override).
  @visibleForTesting
  Future<Map<String, String>> sessionEnvVarsForTest() => sessionEnvVars();

  /// Test seam: the live session deadline clock (gh-1556).
  @visibleForTesting
  SessionDeadline get deadlineForTest => deadline;
}
