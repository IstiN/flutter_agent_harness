/// File-backed [MessagingRepository] over an [ExecutionEnv]: every agent id
/// owns `<root>/<agent>/inbox/*.json` (unread) and `<root>/<agent>/read/`
/// (consumed). Two Fa instances sharing one root (e.g. the session repo of
/// one project) exchange messages through the filesystem — no live process
/// coupling needed.
library;

// ignore_for_file: prefer_initializing_formals

import 'dart:convert';

import '../env/execution_env.dart';
import '../session/session_repo.dart';
import 'agent_message.dart';
import 'messaging_repository.dart';

/// A message parsed from an inbox together with the on-disk path it was
/// read from — gh-2706: drain must unlink the enumerated path, so the
/// pair travels together.
typedef _MessageWithPath = ({AgentMessage message, String path});

/// File-based messaging repository. Layout:
///
/// ```
/// <root>/<agentId>/inbox/<timestamp>_<rand>.json   (unread, name-ordered)
/// <root>/<agentId>/read/<timestamp>_<rand>.json    (consumed)
/// ```
///
/// Message file names start with a UTC timestamp prefix so directory order
/// is arrival order. Agent ids are sanitized for filesystem safety.
final class FileMessagingRepository
    implements MessagingRepository, SelectiveMessagingRepository {
  FileMessagingRepository({
    required ExecutionEnv env,
    required String root,
    String? homeDir,
    String? Function(String slug)? decodeSessionCwd,
  }) : _env = env,
       _root = root,
       _homeDir = homeDir,
       _decodeSessionCwd = decodeSessionCwd;

  final ExecutionEnv _env;
  final String _root;

  /// Exact mailbox root for cross-device delivery diagnostics.
  String get rootForDiagnostics => _root;
  final String? _homeDir;
  final String? Function(String slug)? _decodeSessionCwd;

  static final _unsafeChars = RegExp(r'[^a-zA-Z0-9._-]');

  /// Filesystem-safe directory name for an agent id (`explore:a1` →
  /// `explore_a1`).
  static String sanitizeAgentId(String agentId) =>
      agentId.replaceAll(_unsafeChars, '_');

  String _inboxDir(String agentId) =>
      '$_root/${sanitizeAgentId(agentId)}/inbox';
  String _readDir(String agentId) => '$_root/${sanitizeAgentId(agentId)}/read';

  @override
  Future<void> register(
    String agentId, {
    String? sessionName,
    List<AgentCapability> capabilities = const [],
  }) async {
    try {
      final agentDir = '$_root/${sanitizeAgentId(agentId)}';
      (await _env.createDir('$agentDir/inbox')).getOrThrow();
      await _writeHeartbeat(agentDir);
      final marker = '$agentDir/.id';
      if ((await _env.exists(marker)).valueOrNull != true) {
        (await _env.writeFile(marker, agentId)).getOrThrow();
      }
      final name = sessionName?.trim();
      if (name != null && name.isNotEmpty) {
        // Written unconditionally (not once like .id): sessions can be
        // renamed. The no-op guard below keeps concurrent boots safe.
        final nameMarker = '$agentDir/.name';
        final existingName = (await _env.readTextFile(
          nameMarker,
        )).valueOrNull?.trim();
        if (existingName != name) {
          (await _env.writeFile(nameMarker, name)).getOrThrow();
        }
      }
      await _writeCapabilities(agentDir, capabilities);
      await _clearBusyMarker(agentDir);
      await _reclaimStaleRootMail(agentId);
      await _recordRegistry(agentId, name: name);
    } on Object {
      // Best-effort registration; a failure must not break process startup.
    }
  }

  @override
  Future<void> touch(String agentId, {bool busy = false}) async {
    try {
      final agentDir = '$_root/${sanitizeAgentId(agentId)}';
      if ((await _env.exists(agentDir)).valueOrNull != true) {
        (await _env.createDir(agentDir, recursive: true)).getOrThrow();
      }
      await _writeHeartbeat(agentDir);
      final marker = '$agentDir/.id';
      if ((await _env.exists(marker)).valueOrNull != true) {
        (await _env.writeFile(marker, agentId)).getOrThrow();
      }
      if (busy) {
        await _writeBusyMarker(agentDir);
      } else {
        await _clearBusyMarker(agentDir);
      }
    } on Object {
      // Best-effort heartbeat; a failure must not break the caller's loop.
    }
  }

  /// The `.heartbeat` marker: its mtime is the mailbox's liveness signal for
  /// [directory]. Content is informational (epoch ms).
  Future<void> _writeHeartbeat(String agentDir) async {
    (await _env.writeFile(
      '$agentDir/.heartbeat',
      DateTime.now().millisecondsSinceEpoch.toString(),
    )).getOrThrow();
  }

  /// The `.presence` busy marker: `busy <epochMs>` while the host reports
  /// a run in progress, removed otherwise. [directory] trusts it only
  /// within [busyFreshWindow] — a process that died mid-run must not look
  /// busy forever (the next touch of any state clears the stale marker).
  static const busyFreshWindow = Duration(seconds: 60);

  Future<void> _writeBusyMarker(String agentDir) async {
    (await _env.writeFile(
      '$agentDir/.presence',
      'busy ${DateTime.now().millisecondsSinceEpoch}',
    )).getOrThrow();
  }

  Future<void> _clearBusyMarker(String agentDir) async {
    final marker = '$agentDir/.presence';
    if ((await _env.exists(marker)).valueOrNull == true) {
      (await _env.remove(marker, force: true)).getOrThrow();
    }
  }

  /// The `.capabilities` discovery marker: a JSON list of
  /// [AgentCapability] payloads. An empty list removes a stale marker so a
  /// host that re-registers without capabilities stops advertising them.
  Future<void> _writeCapabilities(
    String agentDir,
    List<AgentCapability> capabilities,
  ) async {
    final marker = '$agentDir/.capabilities';
    if (capabilities.isEmpty) {
      if ((await _env.exists(marker)).valueOrNull == true) {
        (await _env.remove(marker, force: true)).getOrThrow();
      }
      return;
    }
    (await _env.writeFile(
      marker,
      jsonEncode([
        for (final capability in capabilities) capability.toJson().single,
      ]),
    )).getOrThrow();
  }

  /// [AgentPresence.busy] when a fresh busy marker exists, null otherwise
  /// (absent, malformed, or past [busyFreshWindow] — the activity
  /// heuristics decide).
  Future<AgentPresence?> _busyPresence(String mailboxDir) async {
    final text = (await _env.readTextFile(
      '$mailboxDir/.presence',
    )).valueOrNull?.trim();
    if (text == null) return null;
    final parts = text.split(' ');
    if (parts.length != 2 || parts.first != 'busy') return null;
    final markedAtMs = int.tryParse(parts[1]);
    if (markedAtMs == null) return null;
    final age = DateTime.now().difference(
      DateTime.fromMillisecondsSinceEpoch(markedAtMs),
    );
    return age.isNegative || age <= busyFreshWindow ? AgentPresence.busy : null;
  }

  /// The announced capabilities from the `.capabilities` marker; empty
  /// when absent or unreadable.
  Future<List<AgentCapability>> _capabilities(String mailboxDir) async {
    final text = (await _env.readTextFile(
      '$mailboxDir/.capabilities',
    )).valueOrNull;
    if (text == null || text.isEmpty) return const [];
    try {
      return AgentCapability.listFromJson(jsonDecode(text));
    } on FormatException {
      return const [];
    }
  }

  @override
  Future<void> send(AgentMessage message) async {
    // Cross-project routing: the recipient drains only ITS OWN cwd-slug
    // messages root, so a sender-rooted write into a foreign mailbox
    // silently vanishes (a peer fa in another project never sees it).
    // Resolve the mailbox's real root first: the messages-registry.json
    // slug map, then a broad scan of sibling slugs; unknown ids stay local.
    final root = await _resolveRecipientRoot(message.toId);
    await _sendToRoot(message, root);
  }

  /// Delivers through an explicitly attached session channel. Unlike [send],
  /// this never re-resolves through a stale live heartbeat: the channel root
  /// was derived from the owner's actual JSONL path and is authoritative.
  Future<void> sendAtRoot(AgentMessage message) => _sendToRoot(message, _root);

  Future<void> _sendToRoot(AgentMessage message, String root) async {
    final dir = '$root/${sanitizeAgentId(message.toId)}/inbox';
    (await _env.createDir(dir)).getOrThrow();
    final agentDir = '$root/${sanitizeAgentId(message.toId)}';
    // The real (unsanitized) id marker, so directory() can report
    // human-meaningful mailbox names instead of filesystem-safe ones.
    final marker = '$agentDir/.id';
    if ((await _env.exists(marker)).valueOrNull != true) {
      (await _env.writeFile(marker, message.toId)).getOrThrow();
    }
    final fileName = _fileName(message);
    final path = '$dir/$fileName';
    final readPath = '$root/${sanitizeAgentId(message.toId)}/read/$fileName';
    // Stable producer ids (network DM seq/msgId) make a crash AFTER the write
    // but BEFORE the transport ack idempotent on redelivery. A consumed read
    // record is just as authoritative as a pending inbox file.
    if ((await _env.exists(path)).valueOrNull == true ||
        (await _env.exists(readPath)).valueOrNull == true) {
      return;
    }
    (await _env.writeFile(path, jsonEncode(message.toJson()))).getOrThrow();
  }

  /// The messages root that actually backs [agentId]'s mailbox (issue #516):
  /// among every project root holding a mailbox with this id, a LIVE
  /// registration (fresh heartbeat) wins over any stale directory — an
  /// agent that moved projects keeps receiving mail under its CURRENT
  /// root, never in a corpse left under the old one. With no live
  /// registration anywhere the legacy offline semantics hold (the #402
  /// hub/file contract): the registry slug's directory (the agent's last
  /// known project), then the first existing directory, then [_root]
  /// (offline queue; unknown ids stay local).
  Future<String> _resolveRecipientRoot(String agentId) async {
    final sanitized = sanitizeAgentId(agentId);
    final slugDirs =
        (await _env.listDir(_sessionRoot())).valueOrNull ?? const [];
    final existing = <String>[];
    final live = <String>[];
    for (final slugDir in slugDirs) {
      if (slugDir.kind != FileKind.directory) continue;
      final peerMessages = '${slugDir.path}/messages';
      final agentDir = '$peerMessages/$sanitized';
      final marker = (await _env.readTextFile(
        '$agentDir/.id',
      )).valueOrNull?.trim();
      if (marker != agentId) continue;
      existing.add(peerMessages);
      if (await _hasFreshHeartbeat(agentDir)) live.add(peerMessages);
    }
    // Live registration wins: own root first (the local watcher drains
    // it cheapest), then the scan order.
    if (live.isNotEmpty) {
      return live.contains(_root) ? _root : live.first;
    }
    // Stale-only: the registry hint (dir presence is enough — a
    // registration record, not a liveness claim), then any existing dir.
    final slug = await _registrySlugFor(agentId);
    if (slug != null) {
      final hinted = '${_sessionRoot()}/$slug/messages';
      if ((await _env.exists('$hinted/$sanitized')).valueOrNull == true) {
        return hinted;
      }
    }
    if (existing.isNotEmpty) return existing.first;
    return _root;
  }

  /// Whether [agentDir]'s `.heartbeat` marker is fresh (inside
  /// [MailboxEntry.defaultLiveWindow]) — the mailbox is a live
  /// registration, not a stale corpse (issue #516). Absent, malformed, or
  /// unparseable content counts as not live: only a positively fresh
  /// heartbeat may outrank an existing directory.
  Future<bool> _hasFreshHeartbeat(String agentDir) async {
    final text = (await _env.readTextFile(
      '$agentDir/.heartbeat',
    )).valueOrNull?.trim();
    final ms = text == null || text.isEmpty ? null : int.tryParse(text);
    if (ms == null) return false;
    final age = DateTime.now().difference(
      DateTime.fromMillisecondsSinceEpoch(ms),
    );
    return !age.isNegative && age <= MailboxEntry.defaultLiveWindow;
  }

  /// Issue #516 stale-mailbox migration: an agent registering under a new
  /// project root drains the pending inbox of any STALE mailbox holding
  /// its id under another root (drained-once, collision-safe — no message
  /// loss) and removes the corpse so no future delivery can pick it. A
  /// mailbox with a FRESH heartbeat is a live twin (the same id running
  /// elsewhere) — its inbox belongs to its owner and is never touched.
  /// Best-effort: a failing move leaves the stale mailbox in place.
  Future<void> _reclaimStaleRootMail(String agentId) async {
    final sanitized = sanitizeAgentId(agentId);
    final slugDirs =
        (await _env.listDir(_sessionRoot())).valueOrNull ?? const [];
    for (final slugDir in slugDirs) {
      if (slugDir.kind != FileKind.directory) continue;
      final peerMessages = '${slugDir.path}/messages';
      if (peerMessages == _root) continue;
      final agentDir = '$peerMessages/$sanitized';
      final marker = (await _env.readTextFile(
        '$agentDir/.id',
      )).valueOrNull?.trim();
      if (marker != agentId) continue;
      if (await _hasFreshHeartbeat(agentDir)) continue;
      await _moveInboxFiles(
        _env,
        from: '$agentDir/inbox',
        to: '$_root/$sanitized/inbox',
      );
      await _env.remove(agentDir, recursive: true, force: true);
    }
  }

  /// The parsed `~/.fah/messages-registry.json`, or `null` when there is
  /// nothing usable (missing home, absent/corrupt file).
  Future<Map<String, dynamic>?> _readRegistry() async {
    final home = _homeDir;
    if (home == null || home.isEmpty) return null;
    final path = (await _env.joinPath([
      home,
      '.fah',
      'messages-registry.json',
    ])).getOrThrow();
    final existing = await _env.readTextFile(path);
    final text = existing.valueOrNull;
    if (text == null || text.isEmpty) return null;
    try {
      // Shape-guarded (gh-1744 review): a valid-JSON document that is not
      // an object (another tool corrupted the file) is "nothing usable" —
      // an `as` cast here would throw a TypeError that `on FormatException`
      // does not catch and take the whole listing down.
      final decoded = jsonDecode(text);
      return decoded is Map<String, dynamic> ? decoded : null;
    } on FormatException {
      return null;
    }
  }

  Future<String?> _registrySlugFor(String agentId) async {
    final entry = (await _readRegistry())?[agentId];
    if (entry is Map<String, dynamic> && entry['slug'] is String) {
      return entry['slug'] as String;
    }
    return null;
  }

  @override
  Future<List<AgentMessage>> peek(String agentId) async =>
      _readAll(_inboxDir(agentId));

  @override
  Future<List<AgentMessage>> drain(String agentId) => _drain(agentId);

  @override
  Future<List<AgentMessage>> drainById(
    String agentId,
    Set<String> messageIds,
  ) => _drain(agentId, messageIds);

  Future<List<AgentMessage>> _drain(
    String agentId, [
    Set<String>? messageIds,
  ]) async {
    final inbox = _inboxDir(agentId);
    final pending = await _readAllWithPaths(inbox);
    final matched = [
      for (final entry in pending)
        if (messageIds == null || messageIds.contains(entry.message.id)) entry,
    ];
    if (matched.isEmpty) return const [];
    (await _env.createDir(_readDir(agentId))).getOrThrow();
    final drained = <AgentMessage>[];
    for (final (:message, :path) in matched) {
      (await _env.writeFile(
        '${_readDir(agentId)}/${_fileName(message)}',
        jsonEncode(message.toJson()),
      )).getOrThrow();
      // gh-2706: unlink the ENUMERATED path, not a name recomputed from
      // the payload id — out-of-band writers may drop a file whose name
      // differs from the `id` inside, and a recomputed path silently
      // misses the remove (force: true swallows it), re-delivering the
      // same message forever.
      (await _env.remove(path, force: true)).getOrThrow();
      drained.add(message);
    }
    return drained;
  }

  @override
  Future<List<MailboxEntry>> directory() async {
    final sessionRoot = _sessionRoot();
    final entries = <MailboxEntry>[];
    // gh-1744: the registry holds each mailbox's EXACT cwd (written from
    // the live env at registration) — read once, before the slug walk,
    // and preferred over the slug decode whose legacy form is lossy for
    // hyphenated workspaces.
    final registry = await _readRegistry();
    final slugDirs = (await _env.listDir(sessionRoot)).valueOrNull ?? const [];
    for (final slugDir in slugDirs) {
      if (slugDir.kind != FileKind.directory) continue;
      entries.addAll(await _mailboxEntries(slugDir, registry));
    }
    return entries;
  }

  /// Every agent mailbox under one `<slug>/messages` root, in directory
  /// order (reserved names skipped — see [_mailboxEntry]).
  Future<List<MailboxEntry>> _mailboxEntries(
    FileInfo slugDir,
    Map<String, dynamic>? registry,
  ) async {
    final mbDirs =
        (await _env.listDir(_peerMessagesRoot(slugDir))).valueOrNull ??
        const [];
    final entries = <MailboxEntry>[];
    for (final mbDir in mbDirs) {
      if (mbDir.kind != FileKind.directory) continue;
      final entry = await _mailboxEntry(slugDir, mbDir, registry);
      if (entry != null) entries.add(entry);
    }
    return entries;
  }

  /// One mailbox's directory entry, or null for reserved names: dot-dirs
  /// are hidden state, `_scheduled` is the delayed-message store.
  Future<MailboxEntry?> _mailboxEntry(
    FileInfo slugDir,
    FileInfo mbDir,
    Map<String, dynamic>? registry,
  ) async {
    if (mbDir.name.startsWith('.') || mbDir.name.startsWith('_')) {
      return null;
    }
    final id = _nonEmpty(await _markerText('${mbDir.path}/.id')) ?? mbDir.name;
    // Shape-guarded (gh-1744 review): an entry that is valid JSON but
    // not an object (e.g. a plain string written by another tool) must
    // not crash the whole listing with a NoSuchMethodError — the slug
    // decode answers instead.
    final entry = registry?[id];
    final registryCwd = entry is Map<String, dynamic> ? entry['cwd'] : null;
    final cwd =
        _nonEmpty(registryCwd is String ? registryCwd : null) ??
        _decodeSessionCwd?.call(slugDir.name);
    return MailboxEntry(
      id: id,
      name: _nonEmpty(await _markerText('${mbDir.path}/.name')),
      slug: _peerSlug(slugDir),
      cwd: cwd,
      lastActivity: await _lastActivity(mbDir.path),
      presence: await _busyPresence(mbDir.path),
      capabilities: await _capabilities(mbDir.path),
    );
  }

  /// The trimmed content of one mailbox marker file, null when absent.
  Future<String?> _markerText(String path) async =>
      (await _env.readTextFile(path)).valueOrNull?.trim();

  /// [value] when it is a non-empty string, null otherwise.
  static String? _nonEmpty(String? value) =>
      (value != null && value.isNotEmpty) ? value : null;

  /// The newest dated file inside [mailboxDir]: the `.heartbeat` marker at
  /// the top level plus everything in `inbox/` and `read/`. The `.id`
  /// marker is identity (written once), not activity — ignored, and
  /// directory mtimes are ignored too (some [ExecutionEnv] impls report 0
  /// for directories). Null when the mailbox holds no dated files at all.
  Future<DateTime?> _lastActivity(String mailboxDir) async {
    var newestMs = -1;
    void consider(int mtimeMs) {
      if (mtimeMs > newestMs) newestMs = mtimeMs;
    }

    final top = (await _env.listDir(mailboxDir)).valueOrNull;
    if (top != null) {
      for (final item in top) {
        if (item.kind == FileKind.file && item.name == '.heartbeat') {
          consider(item.mtimeMs);
        }
      }
    }
    for (final sub in const ['inbox', 'read']) {
      final items = (await _env.listDir('$mailboxDir/$sub')).valueOrNull;
      if (items == null) continue;
      for (final item in items) {
        if (item.kind == FileKind.file) consider(item.mtimeMs);
      }
    }
    if (newestMs < 0) return null;
    return DateTime.fromMillisecondsSinceEpoch(newestMs, isUtc: true);
  }

  /// The session root that contains all `<slug>/messages` directories.
  String _sessionRoot() {
    final parts = _root.split('/').where((s) => s.isNotEmpty).toList();
    // _root is <sessionRoot>/<slug>/messages.
    if (parts.length < 2) return '/';
    return '/${parts.sublist(0, parts.length - 2).join('/')}';
  }

  /// The messages directory for a peer slug directory.
  String _peerMessagesRoot(FileInfo slugDir) => '${slugDir.path}/messages';

  /// The slug name for a peer slug directory.
  String _peerSlug(FileInfo slugDir) => slugDir.name;

  /// Best-effort registry write so tooling can look up cwd metadata for this
  /// instance's mailboxes without scanning every slug directory. [name]
  /// (session display name) rides along when known so name-based addressing
  /// has a fast path.
  Future<void> _recordRegistry(String agentId, {String? name}) async {
    final home = _homeDir;
    if (home == null || home.isEmpty) return;
    final slug = encodeSessionCwd(_env.cwd);
    // gh-1744: the registry exists so tooling gets the EXACT cwd — the
    // live env knows it, while decoding the slug back is lossy for
    // hyphenated workspaces. Hosts without a slug decoder keep the
    // legacy empty-cwd shape.
    final cwd = _decodeSessionCwd != null ? _env.cwd : '';
    final path = (await _env.joinPath([
      home,
      '.fah',
      'messages-registry.json',
    ])).getOrThrow();
    var registry = <String, dynamic>{};
    final existing = await _env.readTextFile(path);
    final existingText = existing.valueOrNull;
    if (existingText != null && existingText.isNotEmpty) {
      try {
        // Shape-guarded like _readRegistry (gh-1744 review): a non-map
        // document is treated as nothing usable — the fresh entry replaces
        // it instead of crashing the registration.
        final decoded = jsonDecode(existingText);
        if (decoded is Map<String, dynamic>) {
          registry = Map<String, dynamic>.from(decoded);
        }
      } on FormatException {
        registry = {};
      }
    }
    final entry = <String, dynamic>{'slug': slug, 'cwd': cwd};
    final trimmed = name?.trim();
    if (trimmed != null && trimmed.isNotEmpty) entry['name'] = trimmed;
    registry[agentId] = entry;
    final encoded = jsonEncode(registry);
    // No-op when the content is unchanged: two instances booting at once
    // would otherwise read-modify-write the same file concurrently and one
    // writer could tear the other's bytes mid-record.
    if (existingText == encoded) return;
    (await _env.writeFile(path, encoded)).getOrThrow();
  }

  /// Deterministic, collision-resistant file name: the message id already
  /// carries a timestamp + random suffix (see [newMessageId]). The id is
  /// sanitized like agent ids, so a raw payload id from an out-of-band
  /// drop (`../inbox/x`) can never steer a write out of the mailbox —
  /// first-party ids ([newMessageId]) are already safe and pass through
  /// unchanged.
  String _fileName(AgentMessage message) =>
      '${sanitizeAgentId(message.id)}.json';

  /// Every parseable message in [dir] together with the on-disk path it
  /// was read from, in filename order.
  ///
  /// gh-2706: drain must unlink the enumerated file, not a path recomputed
  /// from the payload id — a drop whose name differs from its `id` would
  /// otherwise never be removed and re-deliver forever.
  Future<List<_MessageWithPath>> _readAllWithPaths(String dir) async {
    final result = await _env.listDir(dir);
    final entries = result.valueOrNull;
    if (entries == null) return const [];
    final files = [
      for (final entry in entries)
        if (entry.kind == FileKind.file && entry.name.endsWith('.json'))
          entry.path,
    ]..sort();
    final messages = <_MessageWithPath>[];
    for (final path in files) {
      final text = (await _env.readTextFile(path)).valueOrNull;
      if (text == null) continue;
      try {
        messages.add((
          message: AgentMessage.fromJson(
            jsonDecode(text) as Map<String, dynamic>,
          ),
          path: path,
        ));
      } on FormatException {
        // A torn write never poisons the inbox — skip the file.
      }
    }
    return messages;
  }

  Future<List<AgentMessage>> _readAll(String dir) async => [
    for (final entry in await _readAllWithPaths(dir)) entry.message,
  ];
}

/// Moves pending mail out of orphan mailboxes into [agentId]'s real inbox,
/// returning the number of messages moved. An orphan mailbox appears when
/// a sender addressed this agent with a truncated id (the short form
/// `agent_directory` displays, or an older binary without prefix
/// resolution): the send then created a fresh directory no watcher ever
/// polls (`01a060f2_main` for `01a060f2-7d4b-…_main`) — silent mail loss.
/// An orphan is a `<head>_main` directory whose head is a strict prefix of
/// [agentId]'s own id. Best-effort: a failing move leaves the orphan in
/// place; an emptied orphan directory is removed.
Future<int> reclaimOrphanMailboxMail({
  required ExecutionEnv env,
  required String root,
  required String agentId,
}) async {
  final self = FileMessagingRepository.sanitizeAgentId(agentId);
  const suffix = '_main';
  if (!self.endsWith(suffix)) return 0;
  final selfHead = self.substring(0, self.length - suffix.length);
  final listing = (await env.listDir(root)).valueOrNull ?? const [];
  var moved = 0;
  for (final dir in listing) {
    if (dir.kind != FileKind.directory) continue;
    final name = dir.path.split('/').last;
    if (name == self || !name.endsWith(suffix)) continue;
    final head = name.substring(0, name.length - suffix.length);
    if (head.isEmpty || !selfHead.startsWith(head)) continue;
    moved += await _moveInboxFiles(
      env,
      from: '${dir.path}/inbox',
      to: '$root/$self/inbox',
    );
    // Best-effort cleanup; a leftover empty orphan is harmless.
    await env.remove(dir.path, recursive: true, force: true);
  }
  return moved;
}

/// Moves every file from [from] into [to], renaming on filename collision
/// so no mail is ever dropped. Returns the number of files moved.
Future<int> _moveInboxFiles(
  ExecutionEnv env, {
  required String from,
  required String to,
}) async {
  final listing = (await env.listDir(from)).valueOrNull;
  if (listing == null) return 0;
  (await env.createDir(to)).getOrThrow();
  var moved = 0;
  for (final file in listing) {
    if (file.kind != FileKind.file) continue;
    final name = file.path.split('/').last;
    var target = '$to/$name';
    if ((await env.exists(target)).valueOrNull == true) {
      final dot = name.lastIndexOf('.');
      target = dot < 0
          ? '$to/${name}_orphan'
          : '$to/${name.substring(0, dot)}_orphan${name.substring(dot)}';
    }
    final text = (await env.readTextFile(file.path)).valueOrNull;
    if (text == null) continue;
    (await env.writeFile(target, text)).getOrThrow();
    (await env.remove(file.path, force: true)).getOrThrow();
    moved++;
  }
  return moved;
}

/// A [MessagingRepository] whose backing implementation can be replaced at
/// runtime. The CLI uses this so the agent messaging fabric can follow the
/// EFFECTIVE session root: when session creation falls back from the shared
/// root (macOS App Group) to `~/.fah/sessions`, the mailboxes must move with
/// it — a fabric pinned to the old root would let an attached app write into
/// inboxes no running process ever drains.
final class SwappableMessagingRepository
    implements MessagingRepository, SelectiveMessagingRepository {
  SwappableMessagingRepository(MessagingRepository initial) : _inner = initial;

  MessagingRepository _inner;

  /// Atomically replaces the delegate repository. In-flight calls finish on
  /// their old delegate; every later call goes to [repo].
  void swap(MessagingRepository repo) => _inner = repo;

  @override
  Future<void> register(
    String agentId, {
    String? sessionName,
    List<AgentCapability> capabilities = const [],
  }) => _inner.register(
    agentId,
    sessionName: sessionName,
    capabilities: capabilities,
  );

  @override
  Future<void> touch(String agentId, {bool busy = false}) =>
      _inner.touch(agentId, busy: busy);

  @override
  Future<void> send(AgentMessage message) => _inner.send(message);

  @override
  Future<List<AgentMessage>> peek(String agentId) => _inner.peek(agentId);

  @override
  Future<List<AgentMessage>> drain(String agentId) => _inner.drain(agentId);

  @override
  Future<List<AgentMessage>> drainById(String agentId, Set<String> messageIds) {
    final inner = _inner;
    if (inner is! SelectiveMessagingRepository) {
      throw StateError('the active messaging repository cannot drain by id');
    }
    return inner.drainById(agentId, messageIds);
  }

  @override
  Future<List<MailboxEntry>> directory() => _inner.directory();
}
