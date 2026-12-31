/// Session-ownership lease + viewer mode for the CLI (#428): a drive-open
/// claims the session's `_owner.json` lease through [FileSessionLeaseStore];
/// a live lease is NEVER seized — the opener becomes a viewer that watches
/// the transcript and forwards composed input to the owner's mailbox
/// through the messaging fabric. Graceful exit releases; staleness frees.
library;

import 'dart:async';
import 'package:meta/meta.dart';
import '../compaction/record_tag.dart' show stripRecordTags;
import '../messaging/file_messaging_repository.dart';
import '../session/session_storage.dart';
import '../session/session_tree.dart';
import '../session/attach/file_attachment.dart';
import '../session/attach/session_attachment.dart';
import '../session/attach/session_lease.dart';
import 'agent_cli.dart';
import 'tui_theme.dart';

typedef ListStringPair = (List<AttachedMessage>, String?);

/// One viewer attachment: this process opened a session whose ownership
/// lease is live. No takeover exists, so this instance only watches the
/// transcript tail and hands composer input to the owner.
/// Internal: shared across the agent_cli facade files.
final class ViewerAttachment {
  ViewerAttachment({
    required this.sessionId,
    required this.sessionPath,
    required this.lease,
    required this.inputChannel,
    required this.eventSource,
  });

  /// The watched session.
  final String sessionId;
  final String sessionPath;

  /// The live lease that blocked the drive — the owner's identity for
  /// the banner, refreshed when the lease flips stale.
  SessionLease lease;

  final FileSessionInputChannel inputChannel;
  final SessionEventSource eventSource;
  StreamSubscription<AttachedSessionEvent>? subscription;

  /// Whether the pre-open backlog has been printed already.
  bool sawBacklog = false;

  /// Whether the lease has gone stale since the last tick — drives the
  /// banner variant and the one-time "owner looks dead" notice.
  bool stale = false;

  Future<void> dispose() async {
    await subscription?.cancel();
    await eventSource.dispose();
  }
}

/// Transcript rows printed from the backlog before live tailing starts.
const int _viewerBacklogCap = 5;

/// The headless/wire-serve lease claim outcome (#428 + #2138).
sealed class HeadlessLeaseClaim {
  const HeadlessLeaseClaim();
}

/// The lease is ours — the run/serve drives.
final class HeadlessLeaseClaimAcquired extends HeadlessLeaseClaim {
  const HeadlessLeaseClaimAcquired();
}

/// A live owner blocked the claim: banner + exit 3 (never a second
/// writer).
final class HeadlessLeaseClaimBlocked extends HeadlessLeaseClaim {
  const HeadlessLeaseClaimBlocked(this.lease, this.sessionPath);

  /// The owner's live lease (banner material).
  final SessionLease lease;

  /// The blocked session's JSONL path (banner identity, gh-2764 AC3).
  final String sessionPath;
}

/// The store could not prove the session free on an enforceable backend:
/// loud note + exit 4 (#2138) — never a crash-handler escape, never an
/// unleased drive.
final class HeadlessLeaseClaimRefused extends HeadlessLeaseClaim {
  const HeadlessLeaseClaimRefused(this.reason);

  /// Which enforcement leg failed.
  final LeaseRefuseReason reason;
}

/// AgentCli lease/viewer half (private members of the CLI library).
extension AgentCliLease on AgentCli {
  /// Claims the ownership lease for the CURRENT session after a
  /// drive-open. Free/expired → acquired (a dead owner is named in a
  /// printed warning); live → viewer mode; no store (or an unenforceable
  /// backend) → today's unleased behavior; publish/verify failure on an
  /// enforceable backend → LOUD refusal, returns false (#2138) — the
  /// caller must not let an unleased drive follow (boot aborts; an
  /// in-process switch restores the previous session via
  /// [reclaimAfterSwitch]).
  @internal
  Future<bool> claimSessionLease() async {
    final store = config.leaseStore;
    final session = this.session;
    if (store == null || session == null || viewer != null) return true;
    final meta = await session.getMetadata();
    final result = await store.acquire(
      sessionFilePath: meta.path,
      sessionId: meta.id,
      host: 'cli',
      bootId: leaseBootId,
      pid: config.processId ?? 0,
      sessionName: await session.getSessionName(),
      tty: config.leaseTerminal,
    );

    switch (result) {
      case LeaseAcquired(:final replaced):
        heldLeasePath = meta.path;
        if (replaced != null) {
          io.writeln(
            tuiWarning(
              'lease: previous owner '
              '${leaseOwnerLabel(sanitizeOneLine(replaced.host))} '
              '(pid ${replaced.pid}) looks dead (stale) — driving fresh',
            ),
          );
        }
      case LeaseBlocked(:final lease):
        await _enterViewerMode(lease: lease, meta: meta);
      case LeaseUnenforced():
        // E5 fail-open: a backend WITHOUT atomic rename never blocks
        // opening a session — drive without enforcement, loudly (gh-2764
        // AC9: fail-open may never be silent).
        _warnOwnershipUnconfirmed();
      case LeaseRefused(:final reason):
        // #2138: the store could not prove the session free on an
        // enforceable backend — a second writer may be live. Refuse the
        // drive loudly; the caller owns the no-unleased-drive follow-up.
        io.writeln(
          tuiError(
            'lease: cannot prove this session is free (${reason.name}) — '
            'the lease store failed to publish/verify; refusing to drive. '
            'Fix the store (or clear a stale .owner.json) and reopen.',
          ),
        );
        return false;
    }
    return true;
  }

  /// Boot gate (#2138): a refused claim aborts the boot loudly — the
  /// process dies before anything can drive unleased (gh-1197 policy).
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> requireLeaseClaim() async {
    if (!await claimSessionLease()) {
      throw StateError(
        'session lease refused — the lease store cannot prove the '
        'session is free; refusing to drive',
      );
    }
  }

  /// Re-claims the lease after an in-process session switch (/reset,
  /// /session). A refused claim (#2138) restores [previousSession] and
  /// re-claims its just-released lease — no unleased drive may follow
  /// the error panel. If even the restore refuses, the store cannot
  /// enforce ownership at all: the CLI prints the loud refusal and stops
  /// CLEANLY (the contained-submit boundary swallows throws by design —
  /// a thrown StateError would silently resume driving a session the
  /// store cannot lease; stopping cannot).
  @internal
  Future<void> reclaimAfterSwitch(Session? previousSession) async {
    await releaseSessionLease();
    if (await claimSessionLease()) return;
    // gh-2764: the restore/stop arms abandon the TARGET session — its
    // deferred resume cap must never fire against the restored (already
    // capped) previous session, nor against an unclaimed one. The
    // deferred restore model_change record (gh-2889) dies with it.
    resumeCapPending = false;
    pendingRestoreModelChange = null;
    if (previousSession != null) {
      session = previousSession;
      notifyPluginSessionReady();
      syncMailboxPrefix();
      herdrSessionSwitched();
      if (await claimSessionLease()) {
        io.writeln(
          tuiWarning(
            'lease: the new session could not be claimed — staying on the '
            'previous session',
          ),
        );
        return;
      }
    }
    io.writeln(
      tuiError(
        'lease: cannot enforce session ownership — the store refuses '
        'every publish/verify; the CLI stops rather than drive unleased. '
        'Fix the store and reopen.',
      ),
    );
    exited = true;
  }

  /// Headless claim (E7): no viewer mode exists here. Acquired → the run
  /// drives; blocked → the owner's live lease (banner + exit 3);
  /// refused → [HeadlessLeaseClaimRefused] (loud note + exit 4, #2138) —
  /// never a throw into the crash handler, never an unleased drive.
  @internal
  Future<HeadlessLeaseClaim> claimSessionLeaseHeadless() async {
    final store = config.leaseStore;
    final session = this.session;
    if (store == null || session == null) {
      return const HeadlessLeaseClaimAcquired();
    }
    final meta = await session.getMetadata();
    final result = await store.acquire(
      sessionFilePath: meta.path,
      sessionId: meta.id,
      host: 'cli',
      bootId: leaseBootId,
      pid: config.processId ?? 0,
      sessionName: await session.getSessionName(),
      tty: config.leaseTerminal,
    );
    switch (result) {
      case LeaseAcquired():
        heldLeasePath = meta.path;
        return const HeadlessLeaseClaimAcquired();
      case LeaseBlocked(:final lease):
        return HeadlessLeaseClaimBlocked(lease, meta.path);
      case LeaseUnenforced():
        _warnOwnershipUnconfirmed();
        return const HeadlessLeaseClaimAcquired();
      case LeaseRefused(:final reason):
        return HeadlessLeaseClaimRefused(reason);
    }
  }

  /// The E5 fail-open voice (gh-2764 AC9): a backend without atomic
  /// rename (or a store that cannot read the sidecar) keeps driving, but
  /// NEVER silently — every co-drive-capable open says so, once per
  /// claim.
  void _warnOwnershipUnconfirmed() {
    io.writeln(
      tuiWarning(
        'lease: ownership unconfirmed on this filesystem — another '
        'process may also drive this session',
      ),
    );
  }

  /// Resolves the headless/wire-serve lease gate (#428 + #2138):
  /// acquired → null (the run drives on); blocked → exit code 3 with the
  /// owner banner; refused → exit code 4 with the loud note. A non-null
  /// result is the process exit code — the run must stop with it.
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<int?> resolveHeadlessLeaseGate() async {
    final claim = await claimSessionLeaseHeadless();
    switch (claim) {
      case HeadlessLeaseClaimAcquired():
        return null;
      case HeadlessLeaseClaimBlocked(:final lease, :final sessionPath):
        io.writeln(
          viewerBannerText(lease, stale: false, sessionPath: sessionPath),
        );
        return 3;
      case HeadlessLeaseClaimRefused(:final reason):
        io.writeln(
          tuiError(
            'lease: cannot prove this session is free (${reason.name}) — '
            'refusing to drive (exit 4)',
          ),
        );
        return 4;
    }
  }

  /// This instance becomes a viewer: tail the transcript, route composed
  /// input to the owner's mailbox. Prints nothing here — the REPLs print
  /// the banner after their own banner ([printViewerBannerIfAny]).
  Future<void> _enterViewerMode({
    required SessionLease lease,
    required SessionMetadata meta,
  }) async {
    final attachment = ViewerAttachment(
      sessionId: meta.id,
      sessionPath: meta.path,
      lease: lease,
      inputChannel: FileSessionInputChannel(
        repository: FileMessagingRepository(env: env, root: messagesRoot),
        fromId: 'fa CLI user',
      ),
      eventSource: FileSessionEventSource(
        env: env,
        resolvePath: (_) async => meta.path,
      ),
    );
    viewer = attachment;
    attachment.subscription = attachment.eventSource
        .watch(meta.id)
        .listen(_onViewerRows);
  }

  /// Tail rows: the first event is the pre-open backlog (printed dimmed,
  /// capped — the transcript already lives in the session file); every
  /// later event is live content from the driving host. A re-anchor
  /// (the primary was rewritten under the watch) prints the recovery
  /// notice before the fresh rows.
  void _onViewerRows(AttachedSessionEvent event) {
    if (event.reanchored) io.writeln(tuiWarning(sessionReanchorNotice));
    _renderViewerRows(viewer, event.appended);
  }

  void _renderViewerRows(
    ViewerAttachment? viewer,
    List<AttachedMessage> appended,
  ) {
    if (viewer == null) return;
    final (rows, caption) = viewerBacklogSlice(appended, viewer.sawBacklog);
    viewer.sawBacklog = true;
    if (caption != null) io.writeln(style.dim(caption));
    for (final row in rows) {
      _printViewerRow(row, dimmed: caption != null);
    }
  }

  void _printViewerRow(AttachedMessage row, {bool dimmed = false}) {
    final text = viewerRowText(row);
    if (dimmed) {
      io.writeln(style.dim(text));
    } else if (row.role == AttachedMessageRole.user) {
      io.writeln(style.bold(text));
    } else {
      io.writeln(text);
    }
  }

  /// The 2s viewer tick: follow the lease only — the owner's mail,
  /// presence, and orphan reclaims are theirs, never a viewer's job.
  /// A live→stale flip prints the reopen notice once.
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> viewerTick() async {
    final viewer = this.viewer;
    if (viewer == null) return;
    final store = config.leaseStore;
    if (store == null || viewer.stale) return;
    final inspect = await store.inspect(viewer.sessionPath);
    if (inspect.state == LeaseState.live) return;
    viewer.stale = true;
    viewer.lease = inspect.lease ?? viewer.lease;
    io.writeln(tuiWarning(viewerStaleNotice(viewer.lease)));
  }

  /// Prints the viewer banner under the boot banner when this instance
  /// opened a leased session.
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> printViewerBannerIfAny() async {
    final viewer = this.viewer;
    if (viewer == null) return;
    io.writeln(
      tuiWarning(
        viewerBannerText(
          viewer.lease,
          stale: viewer.stale,
          sessionPath: viewer.sessionPath,
        ),
      ),
    );
  }

  /// Viewer composer line → the owner's mailbox with CLI attribution.
  /// Never touches the session file (AC3: zero bytes from a viewer).
  /// A STALE viewer (the owner looks dead) refuses loudly instead of
  /// dropping the line into a mailbox nobody reads (gh-2889).
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> viewerSend(String text) async {
    final viewer = this.viewer;
    if (viewer == null) return;
    if (viewer.stale) {
      io.writeln(tuiWarning(viewerSendRefusal(viewer.lease)));
      return;
    }
    try {
      await viewer.inputChannel.send(viewer.sessionId, text);
      io.writeln(
        style.dim(
          '[you → ${leaseOwnerLabel(viewer.lease.host)} '
          '(pid ${viewer.lease.pid})] $text',
        ),
      );
    } on Object catch (error) {
      io.writeln(tuiError('could not deliver to the driving agent: $error'));
    }
  }

  /// Releases OUR lease (graceful exit) and tears down viewer mode.
  /// A viewer never releases the owner's lease.
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> releaseSessionLease() async {
    final viewer = this.viewer;
    if (viewer != null) {
      this.viewer = null;
      await viewer.dispose();
      return;
    }
    final path = heldLeasePath;
    heldLeasePath = null;
    final store = config.leaseStore;
    if (path != null && store != null) {
      await store.release(path, leaseBootId);
    }
  }

  /// Touches the live presence row for the CURRENT session and
  /// re-registers after a /session switch (the boot row belonged to the
  /// session this process opened). A viewer keeps no row at all.
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> touchPresenceForCurrentSession() async {
    final session = this.session;
    if (viewer != null || session == null) return;
    final meta = await session.getMetadata();
    final current = livePresence;
    if (current != null && current.sessionId == meta.id) {
      await current.store.touch(meta.id);
      return;
    }
    if (current != null) {
      await current.store.unregister(current.sessionId);
    }
    livePresence = await registerLivePresence();
  }

  /// Heartbeat for OUR lease (every other inbox tick ≈ 4s, inside the
  /// 15s window): a [LeaseBeatLost] means the lease was lost (expired +
  /// re-taken by another host, or the sidecar is verifiably gone) —
  /// demote to viewer of the new owner. An IO hiccup ([LeaseBeatIoFailed],
  /// #2257) NEVER demotes: ownership stands, the next tick retries, and
  /// persistent failures alarm without touching the owner role.
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> leaseHeartbeat() async {
    if (leaseBeatInFlight || viewer != null) return;
    leaseBeatInFlight = true;
    try {
      final path = heldLeasePath;
      final store = config.leaseStore;
      if (path == null || store == null) return;
      final beat = await store.heartbeat(path, leaseBootId);
      if (beat is! LeaseBeatLost) {
        _absorbLeaseBeat(beat);
        return;
      }
      // A release/session switch or an already-completed demotion wins
      // over this stale beat. In particular, never overwrite a viewer:
      // its event subscription would remain live but become unreachable.
      if (viewer != null || heldLeasePath != path) return;
      await _demoteAfterLeaseLoss(path, store, beat);
    } finally {
      leaseBeatInFlight = false;
    }
  }

  /// The non-loss beats (#2257): renewed zeroes the failure streak; an
  /// IO hiccup keeps ownership — keep driving, retry on the next tick,
  /// and alarm while the failure persists. [LeaseBeatLost] never reaches
  /// here (the caller routes it to [_demoteAfterLeaseLoss]).
  void _absorbLeaseBeat(LeaseBeat beat) {
    switch (beat) {
      case LeaseBeatRenewed():
        leaseBeatFailures = 0;
      case LeaseBeatIoFailed(:final error):
        leaseBeatFailures++;
        if (leaseBeatFailures % leaseBeatAlarmEvery == 0) {
          io.writeln(
            tuiWarning(
              'lease heartbeat failing — fs error: ${error.message} '
              '(ownership kept; retrying)',
            ),
          );
        }
      case LeaseBeatLost():
        break;
    }
  }

  /// The real-loss demote (AC4): viewer transition of the new owner
  /// (or the orphan lease when nothing readable names it) + the
  /// lost-lease notice.
  Future<void> _demoteAfterLeaseLoss(
    String path,
    FileSessionLeaseStore store,
    LeaseBeatLost beat,
  ) async {
    leaseBeatFailures = 0;
    heldLeasePath = null;
    final session = this.session;
    if (session == null) return;
    final meta = await session.getMetadata();
    final inspect = await store.inspect(path);
    if (viewer != null) return;
    await _enterViewerMode(
      lease: inspect.lease ?? beat.lease ?? _orphanLease(meta),
      meta: meta,
    );
    io.writeln(
      tuiWarning(
        'lease: lost — another host is driving this session; you are a '
        'viewer now',
      ),
    );
    await printViewerBannerIfAny();
  }

  SessionLease _orphanLease(SessionMetadata meta) => SessionLease(
    host: 'unknown',
    sessionId: meta.id,
    pid: 0,
    bootId: 'unknown',
    heartbeatAt: '',
    acquiredAt: '',
  );
}

/// How many consecutive lease-heartbeat IO failures between alarms
/// (#2257): the failure is re-reported at every multiple so a sustained
/// fs outage stays visible without spamming every ~4s tick.
@internal
const leaseBeatAlarmEvery = 3;

/// What a viewer may do with a slash command (gh-2764 UT-5/AC2). The
/// policy is central: every dispatch path asks THIS verdict, so a new
/// driver-shaped command lands on the safe side by default.
///
/// Deliberately NOT `@internal`: the rework lap publishes the gate
/// through `agent_cli.dart`'s export show-clause (the facade files
/// resolve it there, the policy test imports the barrel), and
/// `--fatal-warnings` rejects re-exported internal members
/// (`invalid_export_of_internal_element`) — the file's own precedent
/// (`viewerRowText`/`viewerBacklogSlice`/`viewerStaleNotice`) is
/// exported-and-public.
enum ViewerCommandVerdict {
  /// Read-only/local display — safe for a viewer.
  allowed,

  /// An intentional attachment switch (`/reset`, `/session` …): leaves
  /// the viewer, claims the target before any owner work.
  switchOperation,

  /// Driver/owner-session mutation — refused loudly, never executed
  /// against a cached branch.
  refused,
}

/// The viewer capability policy for one slash command (gh-2764 AC2/E10):
/// read-only/navigation/exit run; the switch family intentionally leaves
/// the attachment and claims its target; EVERYTHING else — compaction,
/// model/provider/key changes, modes, approvals, settings, skills,
/// agent runners — is refused. Unknown commands refuse too: a viewer has
/// no business executing commands the driver owns.
ViewerCommandVerdict viewerCommandPolicy(String command) {
  final normalized = command.toLowerCase();
  const local = {'/exit', '/help', '/stats', '/tasks', '/transcript'};
  if (local.contains(normalized)) return ViewerCommandVerdict.allowed;
  const switches = {
    '/reset',
    '/session',
    '/session-new',
    '/sessions',
    '/resume',
    '/handoff',
  };
  if (switches.contains(normalized)) {
    return ViewerCommandVerdict.switchOperation;
  }
  return ViewerCommandVerdict.refused;
}

/// The one loud refusal line for a viewer's denied command: names the
/// command, states why, and hands both escape routes (gh-2764 AC3/E10).
String viewerCommandRefusal(String command) =>
    'viewer: $command drives the session of the agent already running '
    'here — refused. Type /reset for a new independent session (or run '
    'bare `fa`); close and reopen this session to drive it yourself '
    'once the owner is done.';

/// Plain text of one transcript row as a viewer renders it (styles are
/// applied by the caller; dimming and bolding are presentation). The
/// assistant rows strip the model-facing `m<N>` record-tag echoes
/// (gh-2472): the viewer replays record material, and a session recorded
/// before the persist-side echo hygiene still carries the tags on disk.
String viewerRowText(AttachedMessage row) => switch (row.role) {
  AttachedMessageRole.user => 'user: ${row.text}',
  AttachedMessageRole.assistant => stripRecordTags(row.text),
  AttachedMessageRole.tool => '[tool] ${row.toolName ?? ''}',
  AttachedMessageRole.system => row.text,
};

/// Caps the pre-open backlog to the last [_viewerBacklogCap] rows and
/// returns an optional caption naming the hidden remainder. Live rows
/// pass through untouched.
ListStringPair viewerBacklogSlice(List<AttachedMessage> rows, bool sawBacklog) {
  if (sawBacklog) return (rows, null);
  if (rows.length <= _viewerBacklogCap) return (rows, null);
  return (
    rows.sublist(rows.length - _viewerBacklogCap),
    '… ${rows.length - _viewerBacklogCap} earlier rows not shown '
        '— the full transcript lives in the session',
  );
}

/// The once-only notice a viewer prints when the owner's lease flips
/// live → stale under it.
String viewerStaleNotice(SessionLease lease) =>
    'lease: the driving ${leaseOwnerLabel(lease.host)} '
    '(pid ${lease.pid}) looks dead — reopen this session to '
    'drive it';

/// The loud refusal a STALE viewer prints on a composer line instead of
/// delivering it into a dead owner's mailbox (gh-2889): names the dead
/// owner, states the message was not sent, and names the reopen route.
/// Distinct from [viewerStaleNotice] so the once-only notice counter is
/// never disturbed by repeated sends.
String viewerSendRefusal(SessionLease lease) =>
    'viewer: the driving ${leaseOwnerLabel(lease.host)} '
    '(pid ${lease.pid}) looks dead — message NOT sent; '
    'reopen this session to drive it';
