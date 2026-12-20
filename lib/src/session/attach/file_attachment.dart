/// File-backed attached-session transport: [SessionEventSource] tails
/// the session JSONL through the [ExecutionEnv] filesystem; the input
/// channel rides the agent messaging fabric ([AgentMessageKind.user] to
/// the session's `main` mailbox). Works for any two Fa processes sharing
/// the sessions root (the macOS App Group) — the CLI owns the JSONL, the
/// app only reads it and hands input over.
library;

// ignore_for_file: prefer_initializing_formals

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import '../../context.dart';
import '../../env/execution_env.dart';
import '../../messaging/agent_message.dart';
import '../../messaging/file_messaging_repository.dart';
import '../../types.dart';
import '../session_record.dart';
import 'session_attachment.dart';

final class FileSessionEventSource implements SessionEventSource {
  /// Creates the source. [resolvePath] maps a session id to its JSONL
  /// path (the host resolves it however it likes — typically
  /// `JsonlSessionRepo.list` metadata); [pollInterval] is injectable for
  /// tests.
  FileSessionEventSource({
    required ExecutionEnv env,
    required Future<String?> Function(String sessionId) resolvePath,
    Duration pollInterval = const Duration(seconds: 1),
  }) : _env = env,
       _resolvePath = resolvePath,
       _pollInterval = pollInterval;

  final ExecutionEnv _env;
  final Future<String?> Function(String sessionId) _resolvePath;
  final Duration _pollInterval;

  final _controllers = <String, StreamController<AttachedSessionEvent>>{};
  final _watchers = <String, Future<void>>{};
  final _deliveredLines = <String, int>{};
  final _lastRecordIds = <String, String?>{};
  final _disposed = false;

  /// Byte cursors for ranged backends (gh-2764 AC7/IT-6): the offset of
  /// the first UNSEEN byte, the start offset of the last COMPLETE line
  /// (the append probe), and its leading bytes (≤ probe length). Appends
  /// keep the probe in place; a rewrite moves it — detected regardless
  /// of whether the rewrite grew, shrank, or kept the size equal (E8).
  final _deliveredBytes = <String, int>{};
  final _lastLineStart = <String, int>{};
  final _lastLineProbe = <String, Uint8List?>{};

  /// The file's first bytes (≤ probe budget), kept from the baseline
  /// when the baseline read covered the head. With the last-line probe
  /// it bounds equal-size rewrite detection to both ends of the
  /// delivered region without ever re-reading the middle.
  final _headProbe = <String, Uint8List?>{};

  /// How far back the baseline tail reads (gh-2764: the cost must scale
  /// with the displayed backlog plus new bytes, never total size).
  static const _tailBudgetBytes = 64 * 1024;

  @override
  Stream<AttachedSessionEvent> watch(String sessionId) {
    final existing = _controllers[sessionId];
    if (existing != null) return existing.stream;
    final controller = StreamController<AttachedSessionEvent>();
    _controllers[sessionId] = controller;
    _watchers[sessionId] = _runWatcher(sessionId, controller);
    return controller.stream;
  }

  Future<void> _runWatcher(
    String sessionId,
    StreamController<AttachedSessionEvent> controller,
  ) async {
    // First poll establishes the baseline and emits the backlog; every
    // later poll emits only what grew. A missing file is not an error —
    // the owning process creates the JSONL lazily. Ranged backends use
    // the byte-cursor transport (bounded tail + incremental ranges);
    // everything else keeps the whole-file poll (web, legacy envs).
    while (!controller.isClosed && !_disposed) {
      final path = await _resolvePath(sessionId);
      if (path != null) {
        if (_env is RangedReadFileSystem) {
          await _pollRanged(
            sessionId,
            path,
            _env as RangedReadFileSystem,
            controller,
          );
        } else {
          await _pollWholeFile(sessionId, path, controller);
        }
      }
      await Future<void>.delayed(_pollInterval);
    }
  }

  /// The ranged poll (gh-2764 AC7): bounded baseline tail, then
  /// incremental byte ranges. A rewrite under the watch (probe moved /
  /// shrank / equal-size swap) re-anchors on record identity; a transient
  /// read failure keeps the cursor.
  Future<void> _pollRanged(
    String sessionId,
    String path,
    RangedReadFileSystem ranged,
    StreamController<AttachedSessionEvent> controller,
  ) async {
    final info = (await _env.fileInfo(path)).valueOrNull;
    if (info == null || info.kind != FileKind.file) {
      // Missing/unreadable primary: keep cursor and anchor (E8) — an
      // unreadable poll is not an empty-file rewrite.
      return;
    }
    final start = _deliveredBytes[sessionId];
    if (start == null) {
      await _baselineRanged(sessionId, path, info, ranged, controller);
      return;
    }
    if (info.size < start) {
      await _reanchorRanged(sessionId, path, info, ranged, controller);
      return;
    }
    if (info.size == start) {
      // Equal size is not proof of equality (E8): a same-size rewrite —
      // a swap, a drop+append that lands at the same byte count — has no
      // byte-cursor signal. Verify through the two bounded probes (head
      // + last complete line; ≤ 1 KB per idle poll — still proportional,
      // never a whole-file re-read). A mismatch anywhere re-anchors.
      final intact = await _probesIntact(sessionId, path, ranged, info);
      if (intact) return;
      await _reanchorRanged(sessionId, path, info, ranged, controller);
      return;
    }
    if (info.size > start) {
      // Append-shape verification (E8): the probed regions must still
      // sit at their offsets. A moved probe is a rewrite regardless of
      // the new size.
      if (!await _probesIntact(sessionId, path, ranged, info)) {
        await _reanchorRanged(sessionId, path, info, ranged, controller);
        return;
      }
      final chunk = (await ranged.readRange(
        path,
        start,
        info.size,
      )).valueOrNull;
      if (chunk == null) return; // transient: keep cursor and anchor
      // Only complete lines (through the last \n) are consumed; a torn
      // tail stays for the next poll (delivered exactly once).
      var consumed = _lastNewline(chunk);
      if (consumed < 0) return; // nothing complete yet
      consumed++; // through the newline
      final lines = _completeLines(chunk, consumed);
      _deliveredBytes[sessionId] = start + consumed;
      final lastProbe = _lastProbeOfChunk(chunk, start, consumed);
      if (lastProbe != null) {
        _lastLineStart[sessionId] = lastProbe.start;
        _lastLineProbe[sessionId] = lastProbe.probe;
      }
      await _emitParsed(sessionId, controller, lines, reanchored: false);
    }
  }

  /// Whether both bounded probes still match the delivered state: the
  /// last complete line at its offset, and (when the baseline covered
  /// the head) the file head. Null/short reads keep the current state —
  /// a transient read failure never invents a rewrite.
  Future<bool> _probesIntact(
    String sessionId,
    String path,
    RangedReadFileSystem ranged,
    FileInfo info,
  ) async {
    final probe = _lastLineProbe[sessionId];
    final lineStart = _lastLineStart[sessionId];
    if (probe != null && lineStart != null && lineStart < info.size) {
      final checked = await ranged.readRange(
        path,
        lineStart,
        lineStart + probe.length,
      );
      final bytes = checked.valueOrNull;
      // gh-2764 review: null = transient read hiccup — keep the current
      // state (the contract above). Only a genuine mismatch detects the
      // rewrite: while the recorded EOF holds, a short read at this
      // range cannot happen unless the file actually shrank.
      if (bytes == null) return true;
      if (!_bytesEqual(bytes, probe)) return false;
    }
    final head = _headProbe[sessionId];
    if (head != null) {
      final checked = await ranged.readRange(path, 0, head.length);
      final bytes = checked.valueOrNull;
      // Same contract for the head probe (gh-2764 review).
      if (bytes == null) return true;
      if (!_bytesEqual(bytes, head)) return false;
    }
    return true;
  }

  /// The baseline poll: one bounded tail read; the cursor lands at the
  /// end of the last complete line.
  Future<void> _baselineRanged(
    String sessionId,
    String path,
    FileInfo info,
    RangedReadFileSystem ranged,
    StreamController<AttachedSessionEvent> controller,
  ) async {
    final from = info.size <= _tailBudgetBytes
        ? 0
        : info.size - _tailBudgetBytes;
    final bytes = (await ranged.readRange(path, from, info.size)).valueOrNull;
    if (bytes == null) return; // retry on the next poll, no cursor yet
    final scan = _scanCompleteLines(bytes, from);
    _deliveredBytes[sessionId] = scan.cursor;
    if (scan.lines.isNotEmpty) {
      _lastLineStart[sessionId] = scan.lineStarts.last;
      _lastLineProbe[sessionId] = _probeOf(bytes, scan.lineStarts.last - from);
    }
    // When the baseline read covered the head, keep its leading bytes as
    // the head probe (E8 equal-size rewrites at the delivered head).
    if (from == 0) {
      _headProbe[sessionId] = _probeOf(bytes, 0);
    }
    _anchorId(sessionId, scan.lines);
    await _emitParsed(sessionId, controller, scan.lines, reanchored: false);
  }

  /// A rewrite under the watch: bounded tail read, resume by record
  /// identity (after the last delivered record when it survived, else
  /// everything visible is unseen). Forward only — history comes from
  /// the normal open path.
  Future<void> _reanchorRanged(
    String sessionId,
    String path,
    FileInfo info,
    RangedReadFileSystem ranged,
    StreamController<AttachedSessionEvent> controller,
  ) async {
    final from = info.size <= _tailBudgetBytes
        ? 0
        : info.size - _tailBudgetBytes;
    final bytes = (await ranged.readRange(path, from, info.size)).valueOrNull;
    if (bytes == null) return; // transient: keep the dead cursor + anchor
    final scan = _scanCompleteLines(bytes, from);
    final resume = _resumeIndex(scan.lines, _lastRecordIds[sessionId]);
    // The cursor jumps to EOF: seen (kept) rows are skipped forward-only
    // and must never be re-read; only the unseen tail is emitted.
    _deliveredBytes[sessionId] = scan.cursor;
    if (scan.lines.isNotEmpty) {
      _lastLineStart[sessionId] = scan.lineStarts.last;
      _lastLineProbe[sessionId] = _probeOf(bytes, scan.lineStarts.last - from);
    }
    // The accepted rewrite IS the state now: refresh the head probe from
    // this read (when it covered the head) so the same rewrite is never
    // re-detected every poll.
    if (from == 0) {
      _headProbe[sessionId] = _probeOf(bytes, 0);
    }
    _anchorId(sessionId, scan.lines);
    final unseen = resume < scan.lines.length
        ? scan.lines.sublist(resume)
        : const <String>[];
    await _emitParsed(sessionId, controller, unseen, reanchored: true);
  }

  /// The whole-file poll (backends without ranged reads — web, legacy
  /// envs): today's line-cursor semantics, byte-identical.
  Future<void> _pollWholeFile(
    String sessionId,
    String path,
    StreamController<AttachedSessionEvent> controller,
  ) async {
    final lines = (await _env.readTextLines(path)).valueOrNull;
    final total = lines?.length ?? 0;
    final start = _deliveredLines[sessionId];
    if (start == null) {
      _deliveredLines[sessionId] = total;
      _anchorId(sessionId, lines);
      if (lines != null) await _emit(sessionId, controller, lines, 0);
    } else if (lines == null) {
      // An unreadable/missing poll is not an empty-file rewrite. Keep
      // both cursor and anchor so a transient failure cannot re-emit the
      // whole transcript on the next successful read.
    } else if (total < start ||
        (total == start && _lastIdOf(lines) != _lastRecordIds[sessionId])) {
      // The primary was rewritten under the watch — segment rotation
      // seeds a header-only file, hard-cap truncation and quarantine heal
      // drop lines, and a drop+append (or a torn line completed between
      // polls) can leave the count unchanged. The line cursor is dead;
      // re-anchor on record identity: resume after the last delivered
      // record when it survived the rewrite, else treat the whole file as
      // unseen (it is all post-rewrite content). Forward only — history
      // comes from the normal open path.
      final resume = _resumeIndex(lines, _lastRecordIds[sessionId]);
      _deliveredLines[sessionId] = total;
      _anchorId(sessionId, lines);
      await _emit(sessionId, controller, lines, resume, reanchored: true);
    } else if (total > start) {
      _deliveredLines[sessionId] = total;
      _anchorId(sessionId, lines);
      await _emit(sessionId, controller, lines, start);
    }
  }

  /// Remembers the anchor for rewrite re-anchoring: the last parseable
  /// record id. A torn tail line decodes to nothing and never regresses an
  /// earlier anchor; on the first poll the backward scan still finds the
  /// last actually-delivered record before that torn tail.
  void _anchorId(String sessionId, List<String>? lines) {
    final id = _lastIdOf(lines);
    if (id != null) _lastRecordIds[sessionId] = id;
  }

  /// Index right after the last delivered record in a rewritten file:
  /// backward scan for the anchor id; 0 when it is gone (everything
  /// surviving is unseen content).
  static int _resumeIndex(List<String> lines, String? anchorId) {
    if (anchorId == null) return 0;
    for (var i = lines.length - 1; i >= 0; i--) {
      if (_recordIdOf(lines[i]) == anchorId) return i + 1;
    }
    return 0;
  }

  /// The top-level `id` of a JSONL line (session id on the header line,
  /// record id on records), null for non-JSON / torn lines.
  static String? _recordIdOf(String line) {
    try {
      final json = jsonDecode(line);
      return json is Map<String, dynamic> ? json['id'] as String? : null;
    } on Object {
      return null;
    }
  }

  /// The last parseable record id, scanning backward over torn/non-record
  /// tail lines. Null when the file is unreadable or has no identifiable
  /// line. In particular, a torn first-observed tail cannot leave the watch
  /// without an anchor and cause a later heal to replay the whole backlog.
  static String? _lastIdOf(List<String>? lines) {
    if (lines == null) return null;
    for (var i = lines.length - 1; i >= 0; i--) {
      final id = _recordIdOf(lines[i]);
      if (id != null) return id;
    }
    return null;
  }

  Future<void> _emit(
    String sessionId,
    StreamController<AttachedSessionEvent> controller,
    List<String> lines,
    int start, {
    bool reanchored = false,
  }) async {
    final appended = <AttachedMessage>[];
    for (final line in lines.skip(start)) {
      final row = _rowFromLine(line);
      if (row != null) appended.add(row);
    }
    await _emitRows(sessionId, controller, appended, reanchored: reanchored);
  }

  /// Emits the rows parsed from the ranged poll's complete lines.
  Future<void> _emitParsed(
    String sessionId,
    StreamController<AttachedSessionEvent> controller,
    List<String> lines, {
    bool reanchored = false,
  }) async {
    final appended = <AttachedMessage>[];
    for (final line in lines) {
      final row = _rowFromLine(line);
      if (row != null) appended.add(row);
    }
    await _emitRows(sessionId, controller, appended, reanchored: reanchored);
  }

  /// A re-anchor emits even without rows: the transition itself is the
  /// message — a rewritten transcript is never silently frozen.
  Future<void> _emitRows(
    String sessionId,
    StreamController<AttachedSessionEvent> controller,
    List<AttachedMessage> appended, {
    required bool reanchored,
  }) async {
    if ((appended.isEmpty && !reanchored) || controller.isClosed) return;
    controller.add(
      AttachedSessionEvent(appended: appended, reanchored: reanchored),
    );
  }

  /// One JSONL line → render row; null for records the view skips
  /// (headers, tool results …). Compaction records are NOT skipped
  /// (gh-2764 AC7): a viewer must never silently hide the owner's
  /// `compaction` / `compact_checkpoint` markers — each becomes a system
  /// row carrying the checkpoint identity and the available statistics.
  AttachedMessage? _rowFromLine(String line) {
    final trimmed = line.trim();
    if (trimmed.isEmpty) return null;
    final Map<String, dynamic> json;
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is! Map<String, dynamic>) return null;
      json = decoded;
    } on Object {
      return null; // torn write — the next poll re-reads cleanly
    }
    if (json['type'] == 'compaction') return _compactionRow(json);
    if (json['type'] == 'compact_checkpoint') return _checkpointRow(json);
    if (json['type'] != 'message') return null;
    final MessageRecord record;
    try {
      final parsed = SessionRecord.fromJson(json);
      if (parsed is! MessageRecord) return null;
      record = parsed;
    } on Object {
      return null;
    }
    return attachedRowFromMessage(record.message);
  }

  /// The classic compaction marker → a system row with the summary and
  /// the tokens it folded.
  AttachedMessage? _compactionRow(Map<String, dynamic> json) {
    final summary = (json['summary'] as String?)?.trim() ?? '';
    final tokens = json['tokensBefore'];
    final stats = tokens is int && tokens > 0
        ? ' — ~$tokens tokens folded'
        : '';
    // A fold with an empty summary and no statistic is still a fold —
    // never silently hidden (AC7, review digest).
    return AttachedMessage(
      role: AttachedMessageRole.system,
      text:
          'compaction: ${summary.isEmpty ? 'context folded' : summary}'
          '$stats',
    );
  }

  /// The structured checkpoint → a system row carrying the incident
  /// identity: checkpoint id, parent, covered count (E9: a viewer
  /// surfaces the fold, never merges branches).
  AttachedMessage? _checkpointRow(Map<String, dynamic> json) {
    final id = json['id'];
    final parent = json['parentId'];
    final through = json['lastRecordId'];
    final covers = json['coversRecordIds'];
    final count = covers is List ? covers.length : null;
    final buffer = StringBuffer('compaction checkpoint');
    if (id is String && id.isNotEmpty) buffer.write(' $id');
    if (parent is String && parent.isNotEmpty) {
      buffer.write(' (parent $parent)');
    }
    if (through is String && through.isNotEmpty) {
      buffer.write(' through $through');
    }
    if (count != null) buffer.write(' — $count record(s) folded');
    return AttachedMessage(
      role: AttachedMessageRole.system,
      text: buffer.toString(),
    );
  }

  @override
  Future<void> dispose() async {
    for (final controller in _controllers.values) {
      if (!controller.isClosed) await controller.close();
    }
    _controllers.clear();
    _watchers.clear();
    _deliveredLines.clear();
    _lastRecordIds.clear();
    _deliveredBytes.clear();
    _lastLineStart.clear();
    _lastLineProbe.clear();
    _headProbe.clear();
  }
}

/// The byte scan of one ranged read: the COMPLETE lines (each ended by
/// its newline) with their absolute start offsets, and the cursor after
/// the last complete line. A partial tail line is not a line yet.
class _ByteScan {
  _ByteScan(this.lines, this.lineStarts, this.cursor);

  final List<String> lines;
  final List<int> lineStarts;
  final int cursor;
}

/// Walks [bytes] (read from absolute offset [baseOffset]) and returns the
/// complete lines plus offsets. A non-newline-terminated tail stays out.
_ByteScan _scanCompleteLines(Uint8List bytes, int baseOffset) {
  final lines = <String>[];
  final starts = <int>[];
  var lineStart = 0;
  for (var i = 0; i < bytes.length; i++) {
    if (bytes[i] == 0x0A) {
      starts.add(baseOffset + lineStart);
      lines.add(_decode(bytes, lineStart, i));
      lineStart = i + 1;
    }
  }
  return _ByteScan(lines, starts, baseOffset + lineStart);
}

/// The complete lines inside [bytes] where [consumed] bytes (through the
/// last newline) are final.
List<String> _completeLines(Uint8List bytes, int consumed) {
  final lines = <String>[];
  var lineStart = 0;
  for (var i = 0; i < consumed; i++) {
    if (bytes[i] == 0x0A) {
      lines.add(_decode(bytes, lineStart, i));
      lineStart = i + 1;
    }
  }
  return lines;
}

/// The first [_probeBudget]-capped slice of the line starting at [within]
/// (a RELATIVE index into [bytes]) — the rewrite probe.
Uint8List _probeOf(Uint8List bytes, int within) {
  final end = within + _probeBudget;
  return Uint8List.fromList(
    bytes.sublist(within, end > bytes.length ? bytes.length : end),
  );
}

const int _probeBudget = 512;

/// The rewrite probe carried out of a ranged chunk: the absolute start
/// offset and the capped first-slice of the chunk's LAST complete line.
typedef _LastLineProbe = ({int start, Uint8List probe});

/// After consuming [consumed] bytes of [chunk], the absolute start offset
/// and probe of the chunk's LAST complete line; null when the chunk has
/// none.
_LastLineProbe? _lastProbeOfChunk(
  Uint8List chunk,
  int chunkAbsoluteStart,
  int consumed,
) {
  if (consumed <= 0 || consumed > chunk.length) return null;
  final lastNewline = consumed - 1;
  if (chunk[lastNewline] != 0x0A) return null;
  var lineStart = 0;
  for (var i = lastNewline - 1; i >= 0; i--) {
    if (chunk[i] == 0x0A) {
      lineStart = i + 1;
      break;
    }
  }
  return (
    start: chunkAbsoluteStart + lineStart,
    probe: _probeOf(chunk, lineStart),
  );
}

String _decode(Uint8List bytes, int start, int endExclusive) =>
    utf8.decode(bytes.sublist(start, endExclusive), allowMalformed: true);

/// The last `0x0A` in [bytes], or -1.
int _lastNewline(Uint8List bytes) {
  for (var i = bytes.length - 1; i >= 0; i--) {
    if (bytes[i] == 0x0A) return i;
  }
  return -1;
}

bool _bytesEqual(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// Renders one conversation [Message] as an attached-view row, or null
/// for content the view skips (tool results, empty rows).
AttachedMessage? attachedRowFromMessage(Message message) {
  switch (message) {
    case UserMessage():
      final text = _textOf(message.content);
      if (text == null) return null; // tool results arrive as user rows
      return AttachedMessage(role: AttachedMessageRole.user, text: text);
    case AssistantMessage():
      final text = _textOf(message.content);
      if (text != null && text.isNotEmpty) {
        return AttachedMessage(role: AttachedMessageRole.assistant, text: text);
      }
      final toolName = _toolNameOf(message.content);
      if (toolName != null) {
        return AttachedMessage(
          role: AttachedMessageRole.tool,
          text: '',
          toolName: toolName,
        );
      }
      return null;
    default:
      return null;
  }
}

String? _textOf(Object content) {
  switch (content) {
    case String():
      return content.isEmpty ? null : content;
    case List():
      final buf = StringBuffer();
      for (final block in content) {
        if (block is TextContent) buf.write(block.text);
      }
      final joined = buf.toString();
      return joined.isEmpty ? null : joined;
    default:
      return null;
  }
}

String? _toolNameOf(Object content) {
  if (content is! List) return null;
  for (final block in content) {
    if (block is ToolCall && block.name.isNotEmpty) return block.name;
  }
  return null;
}

/// Hands user input to the session's owning process through the agent
/// messaging fabric: an [AgentMessageKind.user] envelope addressed to the
/// session's `main` mailbox. The CLI's inbox watcher wakes and delivers
/// it as a user turn.
final class FileSessionInputChannel implements SessionInputChannel {
  /// Creates the channel over the fabric at [messagingRoot]. [fromId] is
  /// the attribution the owner's transcript renders (`[from $fromId] …`)
  /// — the app sends as `Fa.app user`, a viewer CLI as `fa CLI user`.
  FileSessionInputChannel({
    required FileMessagingRepository repository,
    this.fromId = 'Fa.app user',
  }) : _repository = repository;

  final FileMessagingRepository _repository;

  /// The sender attribution carried on every sent envelope.
  final String fromId;

  @override
  Future<void> send(String sessionId, String text) async {
    // Absolute cross-instance address: `<sessionId>/main`.
    await _repository.sendAtRoot(
      AgentMessage(
        id: newMessageId(),
        fromId: fromId,
        toId: '$sessionId/main',
        text: text,
        sentAt: DateTime.now().toUtc().toIso8601String(),
        kind: AgentMessageKind.user,
      ),
    );
  }
}
