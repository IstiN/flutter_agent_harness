library;

import 'package:meta/meta.dart';

import '../agent/agent.dart';
import '../approval/approval.dart';
import '../messaging/scheduled_receipts.dart';
import '../task/subagent_manager.dart';
import '../tools/checkpoint_tool.dart' show CheckpointRewindController;
import '../task/task.dart';
import '../ttsr/ttsr.dart';
import 'agent_cli.dart';
import 'fa_tui_stub.dart' if (dart.library.io) 'fa_tui.dart';
import 'prompt_templates.dart' show AgentMode;

extension AgentCliAccessors on AgentCli {
  /// The active mode.
  AgentMode get currentMode => this.currentMode;

  /// The live API key of the active provider connection: boot-resolved,
  /// replaced by a `/provider` switch. The media-slot resolvers read it
  /// per resolution so a same-host slot's main-key reuse follows the
  /// CURRENT connection (the same live accessor `MediaToolServices`
  /// rides), never a boot-pinned value.
  String get apiKey => this.apiKey;

  /// The effective system prompt sent to the model.
  String get systemPrompt => agent.state.systemPrompt;

  /// The underlying [Agent] driving the session.
  Agent get agent => this.agent;

  /// The approval gate attached to the agent: mode, per-tool overrides, and
  /// the session always-allow set (`/approval`, `/allow`).
  ApprovalManager get approval => this.approval;

  /// The checkpoint/rewind controller: its `checkpoint` and `rewind` tools
  /// are registered on the agent, and it applies rewinds at turn end.
  CheckpointRewindController get checkpoints => this.checkpoints;

  /// The TTSR controller, when stream rules are configured ([AgentCliConfig.ttsr]).
  TtsrController? get ttsr => this.ttsr;

  /// The live provider adapter kind (see [providerKind]).
  String get providerKind => this.providerKind;

  /// The active saved custom provider entry's name, or null when the
  /// session runs on a catalog provider or an explicit token. Hosts
  /// persist it with the model triple so a restore can re-pin the same
  /// account (gh-1000).
  String? get activeCustomProviderName => activeCustomName;

  /// The session's retained-subagent registry (tests, the app settings
  /// Agents panel, hosts observing children).
  SubagentManager get subagentManager => this.subagentManager;

  /// The session's task-tool wiring (job registry, subagent registry,
  /// child-session opener) — tests and hosts verifying the lifecycle
  /// wiring read it instead of reaching into private state.
  TaskToolConfig get taskConfig => this.taskConfig;

  /// The active TUI controller for the SIGINT handler in `bin/fah.dart`:
  /// press 1 of the double-press contract (issue #830) reaches the model
  /// through it (composer clear + footer hint). Null in line mode.
  FaTuiController? get tuiController => this.tuiController;

  /// Test seam: drive one inbox-watcher wake tick deterministically.
  @visibleForTesting
  Future<void> inboxWakeTickForTest() => wakeOnInboxMail();

  /// Test seam: simulate a mid-boot session load for the wake gate.
  @visibleForTesting
  set sessionLoadsInFlightForTest(int value) => sessionLoadsInFlight = value;

  /// Test seam: observe/reset the inbox-wake streak without driving ten
  /// real runs. The streak lives in [inboxWakePolicy] — this proxy keeps
  /// the old seam name working for REG tests.
  @visibleForTesting
  int get inboxWakeStreakForTest => inboxWakePolicy.streak;
  @visibleForTesting
  set inboxWakeStreakForTest(int value) => inboxWakePolicy.streak = value;

  /// Test seam: the chain guard's spend counter (issue #2226).
  @visibleForTesting
  int get chainSpendForTest {
    final chain = chainState;
    if (chain == null) return 0;
    final (_, guard) = chain;
    return guard.tokensSpent;
  }

  /// Test seam for the persisted wake-receipt trail (gh-1180 AC4): reads
  /// the non-nullable [scheduledReceipts] the production wake path
  /// writes through. Mirrors the app host's `scheduledReceiptsForTest`.
  @visibleForTesting
  ScheduledReceiptLog get scheduledReceiptsForTest => scheduledReceipts;
}
