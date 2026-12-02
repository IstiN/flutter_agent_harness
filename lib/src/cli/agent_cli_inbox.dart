// Implementation members of [AgentCli] for the agent messaging fabric and
// the idle inbox-wake loop — split out of `agent_cli.dart` to keep it under
// the repo's 2800-line size gate. A facade library importing
// `agent_cli.dart`, so the extension sees the class's public/@internal
// surface with no visibility change.
library;

import 'dart:async';

import 'package:meta/meta.dart';

import '../context.dart';
import '../env/execution_env.dart';
import '../messaging/agent_message.dart';
import '../messaging/chain_loop_guard.dart';
import '../messaging/file_messaging_repository.dart';
import '../messaging/inbox_wake_policy.dart';
import 'network_presence.dart';
import '../messaging/messaging_repository.dart';
import '../messaging/scheduled_messages.dart';
import '../messaging/scheduled_receipts.dart';
import '../network/connector/device_dm.dart'
    show deviceDmReplyAddressPrefix;
import 'agent_hub_panel.dart';
import '../session/session_repo.dart';
import '../task/subagent_scope.dart';
import '../types.dart';

import 'agent_cli.dart';
import 'agent_cli_network.dart';
import '../network/connector/dm_trace.dart';

/// Ceiling for one plugin-inbox drain: a wedged hub RPC must never hold
/// the run's settle hostage.
const Duration _hubDrainTimeout = Duration(seconds: 5);

/// Mention decoration for channel mail, kept separate from sender/route
/// formatting so the steering-line renderer stays a small linear pipeline.
String _channelMention({
  required bool isChannel,
  required String body,
  String? ownDapName,
}) {
  final name = ownDapName?.trim();
  if (!isChannel || name == null || name.isEmpty) return '';
  // The left check rejects email-shaped x@name; the right check keeps
  // @name2 distinct. Punctuation and case variants remain mentions.
  final pattern = RegExp(
    '(?:^|[^A-Za-z0-9_])@${RegExp.escape(name)}(?![A-Za-z0-9_])',
    caseSensitive: false,
  );
  return pattern.hasMatch(body) ? ' [mentions you — you are @$name]' : '';
}

extension AgentCliMessagingFlow on AgentCli {
  /// The main agent's inbox as steering messages: each pending fabric
  /// message becomes a user message attributed to its sender, so the
  /// transcript reads like a chat between agents. A `user`-kind message
  /// (an attached client — the Fa app's attach view — handing over user
  /// input) lands as the user's own words with a dim attribution prefix,
  /// not an agent chat line.
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<List<Message>> mainInboxMessages() async {
    // gh-1556: deadline crossing notices ride the SAME steering flow, ahead
    // of the mail — one-shot per crossing per arming (the clock latches),
    // wrapped in the standard <system-notice> envelope. Unarmed = nothing.
    final messages = <Message>[
      for (final notice in deadline.pollNotices())
        UserMessage.text('<system-notice>\n${notice.text}\n</system-notice>'),
    ];
    final queued = await subagentManager.drainMessages(
      subagentManager.selfId,
    );
    // `run_deliver` (docs/dm-tracing.md): every drained network DM enters
    // the run here — `ageMs` since the phone sent it is the whole inbound
    // latency in one number.
    for (final message in queued) {
      final msgId = networkDmMsgIdOfSender(message.fromId);
      if (msgId != null) {
        logDmTrace(DmHop.runDeliver, msgId, {
          'ageMs': dmAgeMs(message.sentAt),
        });
      }
    }
    // A delivered `user`-kind message IS real user input: it resets the
    // inbox-wake streak exactly like a typed line would. Without this, an
    // attach-driven workflow (terminal open, every message sent from the
    // app) burns the 10-run agent-chat cap and the CLI goes permanently
    // silent on further app mail until restart.
    if (queued.any((message) => message.isUserInput)) {
      inboxWakePolicy.resetStreak();
    }
    // The btw panels: each drained fabric message lands as a bordered
    // panel block at delivery time (issue #277).
    hubPanelsForInbox(queued);
    final ownDapName = _ownDapDisplayName;
    messages.addAll([
      for (final message in queued)
        _steeringLine(
          message.fromId,
          message.text,
          userInput: message.isUserInput,
          channel: message.toId,
          ownDapName: ownDapName,
          fromName: message.fromName,
        ),
    ]);
    // Plugin inboxes (e.g. the hub) join the same steering flow, after
    // the fabric mail. A source that throws is skipped — the steering
    // contract is that this closure never throws.
    for (final inbox in pluginInboxes) {
      final List<AgentMessage> drained;
      try {
        // ponytail: a timed-out drain loses any batch still in flight;
        // retain-future retry only if mail loss on a wedged hub ever
        // matters more than run liveness.
        drained = await inbox.drain().timeout(
          _hubDrainTimeout,
          onTimeout: () {
            io.writeln(
              style.dim('[mail] hub drain timeout — skipping this poll'),
            );
            return <AgentMessage>[];
          },
        );
      } on Object {
        continue;
      }
      if (drained.any((message) => message.kind == AgentMessageKind.user)) {
        inboxWakePolicy.resetStreak();
      }
      messages.addAll([
        for (final message in drained)
          _steeringLine(
            message.fromId,
            message.text,
            userInput: message.kind == AgentMessageKind.user,
            channel: message.toId,
            ownDapName: ownDapName,
            fromName: message.fromName,
          ),
      ]);
    }
    return messages;
  }

  /// Current DAP name, isolated from transport failures like every other
  /// inbox probe. A missing name simply disables mention decoration.
  String? get _ownDapDisplayName {
    try {
      final name = config.dapDisplayNameResolver?.call()?.trim();
      return name == null || name.isEmpty ? null : name;
    } on Object {
      return null;
    }
  }

  /// Sender-attributed steering line for one inbox message: user input
  /// (an attached client handing over the user's words) lands with an
  /// attribution prefix; agent chat reads as a chat line.
  Message _steeringLine(
    String fromId,
    String text, {
    required bool userInput,
    String? channel,
    String? ownDapName,
    String? fromName,
  }) {
    // Channel mail names its channel AND the reply route: without the
    // explicit hint agents tend to DM the sender (a dead end for app
    // members) instead of posting back into the channel (gh-1825).
    final isChannel = channel != null && channel.startsWith('#');
    // The fabric retains the canonical route for durability. Rendering
    // registers/reuses its short alias so neither the provider context nor
    // the model's next tool call needs to handle a high-entropy token.
    final networkPeer = fromId.startsWith(deviceDmReplyAddressPrefix)
        ? subagentManager.registerNetworkDmPeer(
            name: (fromName ?? '').replaceFirst('network DM · ', ''),
            address: fromId,
          )
        : null;
    final routedFromId = networkPeer?.id ?? fromId;
    final isNetworkDm =
        networkPeer != null || subagentManager.isNetworkDmPeerId(fromId);
    final where = isChannel ? ' in $channel' : '';
    final hint = isNetworkDm
        ? '\n[reply with agent_message to: "$routedFromId"]'
        : isChannel
        ? '\n[reply into this channel with agent_message to: "$channel"]'
        : '';
    final body = text.trim();
    final mention = _channelMention(
      isChannel: isChannel,
      body: body,
      ownDapName: ownDapName,
    );
    // The human author first when the transport names them: app members
    // write through the fa_network relay, and a bare relay agent id makes
    // agents greet the relay ("Hello 3cfaee1aa054fe6e!"). The id stays
    // parenthesized — replies route by it.
    final trimmedFromName = fromName?.trim();
    final sender = trimmedFromName != null && trimmedFromName.isNotEmpty
        ? '$trimmedFromName ($routedFromId)'
        : routedFromId;
    return userInput
        ? UserMessage.text('[from $sender$where] $body$mention$hint')
        : UserMessage.text('from $sender$where: $body$mention$hint');
  }

  /// The steering probe: fabric mail pending, or any plugin inbox
  /// reports unread mail. Never throws — a broken plugin probe counts
  /// as empty.
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<bool> mainInboxProbe() async {
    final count = await subagentManager.pendingInboxCount(
      subagentManager.selfId,
    );
    if (count > 0) return true;
    return _anyPluginInboxPending();
  }

  /// Non-draining check across every registered plugin inbox; a probe
  /// that throws counts as empty.
  Future<bool> _anyPluginInboxPending() async {
    for (final inbox in pluginInboxes) {
      final hasPending = inbox.hasPending;
      if (hasPending == null) continue;
      try {
        if (await hasPending()) return true;
      } on Object {
        // Broken probe — the drain still guards itself.
      }
    }
    return false;
  }

  /// The scheduled-records root resolved LIVE from the current env cwd:
  /// [messagesRoot] pins the launch cwd (the fabric mailboxes stay there),
  /// but session-folder adoption (`loadSession` repoints `env.cwd`) must
  /// move the pending queue with it — a pinned root lands records where the
  /// post-adoption sweeps never look (issue #59).
  String get _scheduledMessagesRoot =>
      '${config.sessionRoot}/${encodeSessionCwd(env.cwd)}/messages';

  /// The mailbox of the subagent whose run encloses the caller, or null on
  /// the main agent (gh-970). `schedule_message` resolves "your own
  /// mailbox" through this — the queue's `selfMailbox` always names MAIN,
  /// so without it every child self-reminder landed in main's inbox.
  ///
  /// gh-1947 guard: a zone value can OUTLIVE the child's run — a settle
  /// continuation registered inside a child's scope (its background shell
  /// job) used to start MAIN's wake run still carrying the finished
  /// child's id. The scope is therefore trusted only while that child is
  /// genuinely in flight on the session executor; otherwise the caller is
  /// MAIN and its self-reminders must default to MAIN's mailbox.
  /// Internal: shared across the agent_cli facade files.
  @internal
  String? childSenderMailbox() {
    final id = activeSubagentId();
    if (id == null) return null;
    if (!taskConfig.executor.isInFlight(id)) return null;
    return subagentManager.mailboxOf(id);
  }

  /// Test seam (gh-1947 review): the wired `scheduleSenderMailbox`
  /// resolver — exactly the callback the `schedule_message` tool consults
  /// — driven directly so the `isInFlight` guard's BOTH branches are
  /// unit-pinned (a stale zone scope with no matching in-flight child must
  /// resolve null → MAIN's mailbox; a live child keeps its own) without
  /// driving a full settle-wake e2e per branch.
  @visibleForTesting
  String? scheduleSenderMailboxForTest() => childSenderMailbox();

  /// The wake-receipt trail (gh-1180 AC4) built alongside the queue: the
  /// non-nullable log the idle-wake path writes its wake_attempted /
  /// turn_started / wake_refused events through. A `late final` so the
  /// production wake path can never silently skip the trail because a
  /// lazy initializer has not run yet (review T11).
  /// Internal: shared across the agent_cli facade files.
  @internal
  ScheduledReceiptLog newScheduledReceipts() => ScheduledReceiptLog(
    env: env,
    path: () => '$_scheduledMessagesRoot/_scheduled/receipts.jsonl',
    onError: (text) => io.writeln('[sched] $text'),
  );

  /// Internal: shared across the agent_cli facade files.
  @internal
  ScheduledMessageQueue newScheduledMessages() {
    return ScheduledMessageQueue(
      env: env,
      repo: () => fabricRepository,
      root: () => _scheduledMessagesRoot,
      selfMailbox: () => subagentManager.mailboxOf('main'),
      // Ownership tag for schedule records: a sweeper re-addresses a
      // self-addressed record only when the stored prefix matches this
      // session — another instance's record stays with its owner (#59).
      ownerPrefix: () => subagentManager.mailboxPrefix,
      // gh-1180 AC4: the persisted receipt trail — scheduled / delivered /
      // delivery_failed / scan_failed events keyed by record id, so a
      // post-mortem can tell "timer never fired" from "wake refused".
      // Rides the non-nullable [scheduledReceipts] the wake path also
      // writes through (one log, one trail — review T11).
      receipts: scheduledReceipts,
      // Terminal visibility: a dim line when a scheduled message is created
      // and when it fires, so self-reminders are observable without /tasks.
      // Each transition also re-pushes the TUI indicator row (issue #115).
      onScheduled: (text) {
        io.writeln(style.dim('[sched] $text'));
        unawaited(pushScheduledStatus());
      },
      onFired: (text) {
        io.writeln(style.dim('[sched] $text'));
        hubAddPanel(
          kind: DeferredPanelKind.scheduled,
          from: 'scheduler',
          body: text,
          source: '/schedule',
        );
        unawaited(pushScheduledStatus());
      },
      // Failure isolation (issue #270): a failed delivery is a visible
      // [sched] line, never a dead heartbeat — the record stays for the
      // next sweep.
      onError: (text) {
        io.writeln('[sched] $text');
      },
    );
  }

  /// The prompt-affecting half of [syncMailboxPrefix]: assigns the
  /// mailbox prefix and recomposes (the messaging section rides the
  /// prompt). Split out so the resume budget can project the section
  /// BEFORE the gh-968 parity walk (`loadSession`, issue #1151 review)
  /// without the prefix assignment drifting between the two sites.
  @internal
  void assignMailboxPrefix(String id) {
    subagentManager.mailboxPrefix = id;
    applyPromptComposition();
  }

  /// Internal: shared across the agent_cli facade files.
  @internal
  void syncMailboxPrefix() {
    assignMailboxPrefix(session?.cachedId ?? '');
    // Issue #426: child session headers carry `metadata.parent` from the
    // manager's parentSessionId — pinned empty at construction because
    // the session id does not exist yet. Assign it here (the moment the
    // id materializes) so children of THIS session link back to it
    // instead of being written with `parent: ""`.
    subagentManager.parentSessionId = subagentManager.mailboxPrefix;
    // Re-arm scheduled-message delivery: pending records that came due
    // while another session was active surface in the now-active mailbox
    // (start() is an idempotent re-arm + drain).
    unawaited(scheduledMessages.start());
    unawaited(pushScheduledStatus());
    // Presence: a zero-mail instance is discoverable in agent_directory.
    // The session display name rides along so peers can address this
    // mailbox by name (`--session goal_builder` → `goal_builder/main`).
    final fabric = subagentManager.messaging;
    final prefix = subagentManager.mailboxPrefix;
    if (fabric != null && prefix.isNotEmpty) {
      unawaited(_registerFabricMailbox(fabric, prefix));
    }
    // Device-network presence follows interactive session switches too.
    unawaited(startNetworkPresenceFor(this));
  }

  /// Re-reads the pending scheduled records and pushes the count + nearest
  /// due into the TUI indicator row (issue #115). Best-effort: a failing
  /// scan only means a stale indicator, never a broken flow.
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> pushScheduledStatus() async {
    try {
      final pending = await scheduledMessages.pendingSummary();
      tuiController?.setScheduled(pending.count, pending.nextDueMs);
    } on Object {
      // Indicator only — never let visibility break messaging.
    }
  }

  /// Registers the main mailbox with its session display name (best-effort:
  /// a failure never blocks the session switch).
  Future<void> _registerFabricMailbox(
    MessagingRepository fabric,
    String prefix,
  ) async {
    final name = await session?.getSessionName();
    final trimmed = name?.trim();
    await fabric.register(
      subagentManager.mailboxOf(subagentManager.selfId),
      sessionName: (trimmed == null || trimmed.isEmpty) ? null : trimmed,
      capabilities: config.agentCapabilities,
    );
  }

  /// Best-effort fabric heartbeat: refreshes this instance's mailbox
  /// liveness marker so agent_directory reports it as live between mails.
  /// Internal: shared across the agent_cli facade files.
  @internal
  void touchFabricHeartbeat() {
    updateNetworkPresenceBusyFor(this);
    final fabric = subagentManager.messaging;
    if (fabric == null) return;
    unawaited(
      fabric.touch(
        subagentManager.mailboxOf(subagentManager.selfId),
        // Mid-run the agent is busy: a directory mark distinct from the
        // idle live heartbeat (issue #27 phase 2).
        busy: isBusy,
      ),
    );
  }

  /// The inbox watcher tick: while IDLE, new inter-agent mail starts a turn
  /// (the loop's first steering poll drains the inbox into the run). Mid-run
  /// mail needs no wake — the per-turn steering poll already delivers it.
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> wakeOnInboxMail() async {
    if (exited || isBusy || inboxWakeRunning) return;
    // Issue #2226: the boot-time chain-state restore must land before the
    // first gated decision, or a restart mid-chain under-counts spend.
    await chainStateRestored;
    // The boot race gate (the goal_builder incident): a session load is
    // in flight — the agent is half-loaded (`session` may be null, the
    // boot cap has not run). Starting the wake run HERE made the
    // over-window guard refuse the request and the auto-continuation
    // funnel bail at the null session — "compaction did not run (disabled
    // or nothing to summarize)" — killing the scheduled task BEFORE the
    // boot cap could fix the window. Defer: mail stays pending, the next
    // 2s tick retries once the load (and its cap) settles.
    if (sessionLoadsInFlight > 0) return;
    // The lane decision (gh-1180): user-kind mail always wakes (gating it
    // on the streak would deadlock: no run → no reset → no run);
    // delivered scheduled self-mail is EXEMPT from the cap (a deliberate
    // agent-chosen cadence — the night-watch lane); foreign agent-to-agent
    // chatter stays capped (anti-storm).
    final pending = await subagentManager.pendingInbox(
      subagentManager.selfId,
    );
    _traceDmPickup(pending);
    final pluginPending = await _anyPluginInboxPending();
    if (pending.isEmpty && !pluginPending) return;
    final decision = inboxWakePolicy.wakeDecisionFor(
      pending,
      pluginPending: pluginPending,
    );
    if (!decision.wake) {
      await _onRefusedWake(decision, pending);
      return;
    }
    await _startWakeupRun(decision, pending);
  }

  /// `inbox_pickup` (docs/dm-tracing.md): the idle probe's FIRST
  /// observation of each pending network DM, `ageMs` since it was sent —
  /// repeated ticks over the same pending mail are silent.
  void _traceDmPickup(List<AgentMessage> pending) {
    final seen = ioState.dmPickupSeen;
    for (final message in pending) {
      final msgId = networkDmMsgIdOfSender(message.fromId);
      if (msgId == null || !seen.add(msgId)) continue;
      if (seen.length > dmPickupSeenCapacity) seen.remove(seen.first);
      logDmTrace(DmHop.inboxPickup, msgId, {
        'ageMs': dmAgeMs(message.sentAt),
      });
    }
  }

  /// The allowed-wake arm of [wakeOnInboxMail] (CRAP refactor, behavior
  /// identical): starts the mail run and books its budget lane.
  Future<void> _startWakeupRun(
    InboxWakeDecision decision,
    List<AgentMessage> pending,
  ) async {
    // The policy books cap-consuming wakes itself (its streak is the one
    // source of truth; the legacy seam proxies it).
    inboxWakeRunning = true;
    // Issue #2226: chatter and cap-off rapid self-spins feed the chain
    // budget. A deliberate scheduled cadence remains exempt, and a positive
    // legacy cap remains a distinct bound rather than hidden budget spend.
    activeChainWakeBooksSpend =
        decision.lane == InboxWakeLane.chatter ||
        (decision.lane == InboxWakeLane.scheduledSelf &&
            decision.countsAgainstCap &&
            inboxWakePolicy.maxStreak == 0);
    final count = pending.length;
    io.writeln(
      style.dim(
        count > 0
            ? '[mail] $count new message(s) — waking up to answer'
            : '[mail] new hub message(s) — waking up to answer',
      ),
    );
    await scheduledReceipts.append('wake_attempted', {
      'lane': decision.lane.name,
      'ids': [for (final message in pending) message.id],
    });
    await scheduledReceipts.append('turn_started', {
      'lane': decision.lane.name,
      'ids': [for (final message in pending) message.id],
    });
    startRun(
      '<system-notice>New inter-agent mail arrived '
      '${count > 0 ? '($count message(s))' : '(hub mail)'} — the messages '
      'follow below as user messages. Read them and act: reply via the '
      "sender's messaging tool (agent_message for fabric addresses, dap_dm "
      'for hub peers) when a response is expected, or just incorporate the '
      'information.</system-notice>',
    );
    unawaited(
      settled.whenComplete(() {
        inboxWakeRunning = false;
        activeChainWakeBooksSpend = false;
      }),
    );
  }

  /// The refusal arm of [wakeOnInboxMail] (CRAP refactor, behavior
  /// identical): gh-1180 AC4 + issue #2226 AC5 — every refusal is
  /// receipted AND visible; the #2226 pauses additionally render the
  /// full digest card (never a silent drop, never a bare one-liner).
  /// Both ride the policy's once-per-EPISODE gate (review T1): the gate
  /// holds until user input arrives, so per-tick appends would grow
  /// receipts.jsonl by ~43k duplicate lines/day. The episode latch
  /// lives in the policy next to the streak (review T2) and re-arms on
  /// the same resets — a user input or an allowed non-exempt wake — so
  /// a repeat episode is announced and receipted again.
  Future<void> _onRefusedWake(
    InboxWakeDecision decision,
    List<AgentMessage> pending,
  ) async {
    if (!inboxWakePolicy.announceRefusal()) return;
    final pauseReason = decision.pauseReason;
    if (pauseReason == 'loop' || pauseReason == 'budget') {
      for (final line in chainPauseDigestLines(
        reason: pauseReason == 'loop'
            ? ChainPauseReason.loop
            : ChainPauseReason.budget,
        evidence: decision.refusalReason ?? '',
        pendingCount: pending.length,
      )) {
        io.writeln(style.dim(line));
      }
      await scheduledReceipts.append('wake_attempted', {
        'lane': decision.lane.name,
        'ids': [for (final message in pending) message.id],
      });
      await scheduledReceipts.append('chain_paused', {
        'reason': pauseReason,
        'evidence': decision.refusalReason,
        'pending': pending.length,
      });
      return;
    }
    // The legacy cap keeps the gh-1180 one-liner + receipt shape.
    io.writeln(style.dim('[mail] wake refused — ${decision.refusalReason}'));
    await scheduledReceipts.append('wake_attempted', {
      'lane': decision.lane.name,
      'ids': [for (final message in pending) message.id],
    });
    await scheduledReceipts.append('wake_refused', {
      'lane': decision.lane.name,
      'reason': decision.refusalReason,
    });
  }

  /// Receive-side healing: a sender running an older binary (or any tool
  /// scripting the fabric directly) can address this agent with a truncated
  /// id — the send lands in a fresh mailbox directory no watcher polls and
  /// the message is silently lost. Sweep orphan mailboxes into the real
  /// inbox before the drain so the mail is never lost. Best-effort; runs on
  /// the file-backed local root only (this host's messages root).
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> reclaimOrphanFabricMail() async {
    try {
      await reclaimOrphanMailboxMail(
        env: env,
        root: messagesRoot,
        agentId: subagentManager.mailboxOf(subagentManager.selfId),
      );
      // Catch-up sweep: records scheduled by a previous process (or a
      // sibling pane that exited) come due with nobody armed for them —
      // deliver here so the reminder still surfaces (issue #59).
      await scheduledMessages.deliverDue();
    } on Object {
      // Never let fabric hygiene break the watcher tick.
    }
  }
}

/// Builds the detached wake command for an asleep mailbox:
/// `nohup <exe> --session <id> "<prompt>" >/dev/null 2>&1 &`. Single
/// quotes every shell word and falls back to `fa` on PATH when
/// [wakeExecutable] is null/empty. The stable id is mandatory: a display
/// name can be shared by several sessions, and a headless wake cannot resolve
/// the interactive same-name picker. [sessionName] remains only for source
/// compatibility with older embedders and is deliberately not an address.
String mailboxWakeCommand({
  String? wakeExecutable,
  required String sessionId,
  String? sessionName,
}) {
  final exe = (wakeExecutable == null || wakeExecutable.isEmpty)
      ? 'fa'
      : wakeExecutable;
  String q(String s) => "'${s.replaceAll("'", r"'\''")}'";
  return 'nohup ${q(exe)} --session ${q(sessionId)} '
      '${q(wakePromptText)} >/dev/null 2>&1 & echo woken';
}

/// Spawns the detached headless wake run of an asleep mailbox in [cwd]
/// (the command comes from [mailboxWakeCommand]). Returns an error text or
/// null on success.
///
/// gh-1744: a mailbox cwd can name a directory that does not exist (a
/// legacy lossy slug decode, or a workspace moved away) — spawning there
/// dies as `ProcessException: No such file or directory` and the asleep
/// mailbox can never be woken. The working directory is verified first
/// (existing and not a plain file) and the refusal names the path, so the
/// tool note explains the wake failure instead of surfacing a raw process
/// exception.
///
/// What is guaranteed is backend kind semantics, not link resolution: the
/// real IO env stats THROUGH symlinks (`FileStat.stat` — a link to a
/// directory reports [FileKind.directory], so symlinked workspaces wake),
/// and [MemoryExecutionEnv] has no symlink model, so no current backend
/// produces [FileKind.symlink] here. The guard's explicit symlink
/// allowance is defensive, for a backend honoring pi's documented lstat
/// contract ("symlinks are not followed automatically"): there a
/// symlink-kind path naming an existing directory must still wake — the
/// spawn itself follows the link (pinned by
/// `test/cli/agent_cli_mailbox_wake_test.dart`). On such a backend a link
/// to a plain file also passes this check and fails at the spawn; that
/// hole is accepted while no backend reports the kind.
Future<String?> launchMailboxWake({
  required ExecutionEnv env,
  String? wakeExecutable,
  required String cwd,
  required String sessionId,
  String? sessionName,
}) async {
  final info = await env.fileInfo(cwd);
  final kind = info.valueOrNull?.kind;
  if (info.isErr || (kind != FileKind.directory && kind != FileKind.symlink)) {
    return 'working directory does not exist: $cwd';
  }
  final command = mailboxWakeCommand(
    wakeExecutable: wakeExecutable,
    sessionId: sessionId,
    sessionName: sessionName,
  );
  final result = await env.exec(command, options: ShellExecOptions(cwd: cwd));
  return result.isOk
      ? null
      : 'shell exec failed: ${result.errorOrNull?.message ?? 'unknown error'}';
}

/// The prompt the headless wake run starts with — the inbox drain delivers
/// the pending mail into the turn; the session file is shared.
const wakePromptText =
    'You have pending inbox messages; read your inbox and handle them now.';
