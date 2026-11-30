/// Session image externalization (issue #2509): inline base64 image
/// payloads leave the session JSONL into a content-addressed blob
/// registry beside the session file.
///
/// The measured evidence: ≈85–90% of a 7.4 GiB session ledger's bytes
/// were image payloads. With this module on, a persisted message record
/// carries a content-addressed reference instead of the inline base64:
///
/// ```json
/// {"type":"imageRef","sha":"<64 hex>","mimeType":"image/png","bytes":123}
/// ```
///
/// The sha is the SHA-256 of the DECODED image bytes — the file's content
/// address. `[Image N]` numbering stays identical between an inline
/// (legacy) and an externalized record regardless of the blob naming:
/// the per-request registry (`../agent/image_registry.dart`) recomputes
/// its content keys from the hydrated bytes, which are bit-identical.
///
/// Registry layout: `<dir-of-session-file>/images/<sha>.bin`, holding the
/// DECODED image bytes. The record carries the sha only — never a path —
/// so refs resolve on every host from the file's own location
/// (registry-relative addressing, the cross-host AC). Duplicate writes
/// dedup by sha AND size (a torn crash-write is rewritten, never
/// trusted); hydration verifies the sha over the blob bytes, so a blob
/// that does not hash to its name is treated as missing and degrades —
/// wrong bytes can never hydrate. Orphaned blobs (session deletion,
/// hard-cap record drops) are inert and reclaimable by a future vacuum.
///
/// Read path: the JSON decode of an `imageRef` block lands as an
/// [ImageContent] carrying a `session-image://<sha>` data URI (see
/// `imageRefDataUri`); the async loaders hydrate those back to the real
/// bytes ([hydrateSessionImageRecords]) so every consumer — projection,
/// providers, expand — sees exactly the image that was attached. A blob
/// that cannot be read stays a URI; the request build degrades it to an
/// unavailable note instead of ever shipping a URI as payload bytes.
/// Only a sha matching [isValidImageRefSha] ever reaches a path join —
/// a crafted or corrupted ref degrades, never escapes the registry dir.
///
/// Append path: [encodeRecordLine] writes blobs BEFORE the record line
/// lands (a crash between the two leaves an inert orphan blob, never a
/// dangling ref); blob writes go through temp + atomic rename where the
/// filesystem supports it, so a partial write can never masquerade as a
/// complete blob. A registry write failure falls back to the legacy
/// inline line — persistence never fails and never loses bytes because
/// registry IO hiccuped.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../context.dart';
import '../env/execution_env.dart';
import '../types.dart';
import 'session_chunk_reader.dart' show SessionChunk, SessionChunkEntry;
import 'session_record.dart';

/// The registry directory beside a session file: the parent directory of
/// [sessionFilePath] plus `images`.
String sessionImageRegistryDir(String sessionFilePath) {
  final slash = sessionFilePath.lastIndexOf('/');
  if (slash <= 0) return 'images';
  return '${sessionFilePath.substring(0, slash)}/images';
}

/// The blob file for [sha] inside [registryDir]. Callers pass only shas
/// that satisfy [isValidImageRefSha] — the join must never be reachable
/// with crafted bytes (review round 1, path-escape finding).
String sessionImageBlobPath(String registryDir, String sha) =>
    '$registryDir/$sha.bin';

/// The content address of an image: SHA-256 over the DECODED bytes
/// ([isValidImageRefSha] from `../types.dart` names the accepted shape).
String sessionImageSha(Uint8List bytes) => sha256.convert(bytes).toString();

/// Whether a registry blob at [blobPath] already holds exactly [bytes]:
/// the dedup probe compares SIZE, not bare existence — a torn crash-write
/// (short file) is rewritten, never trusted (review round 1).
Future<bool> blobHoldsBytes(
  FileSystem fs,
  String blobPath,
  Uint8List bytes,
) async {
  final info = await fs.fileInfo(blobPath);
  final size = info.valueOrNull?.size;
  return size != null && size == bytes.length;
}

/// Writes [bytes] to [blobPath] through temp + atomic rename where the
/// filesystem supports it, so a partial write can never masquerade as a
/// complete blob (review round 1). Returns false when the write failed —
/// the caller falls back to inline persistence. A failed temp stays on
/// disk as an INERT orphan (`<sha>.bin.tmp-NNN` — exact-name blob reads
/// never resolve it, the slim part-glob never matches it) under the same
/// inert-orphan contract as the blobs themselves, reclaimable by the
/// future vacuum; session-zone files are removed only through the
/// session_repo.dart deletion gate, so this module never deletes.
Future<bool> writeBlobBytes(
  FileSystem fs,
  String blobPath,
  Uint8List bytes,
) async {
  final created = await fs.createDir(
    blobPath.substring(0, blobPath.lastIndexOf('/')),
    recursive: true,
  );
  if (created.isErr) return false;
  final Object maybeRenamable = fs;
  if (maybeRenamable is! RenamableFileSystem) {
    return !(await fs.writeBinaryFile(blobPath, bytes)).isErr;
  }
  final tempPath =
      '$blobPath.tmp-${DateTime.now().microsecondsSinceEpoch % 1000000}';
  final written = await fs.writeBinaryFile(tempPath, bytes);
  if (written.isErr) return false;
  final renamed = await maybeRenamable.renamePath(tempPath, blobPath);
  return renamed.isOk;
}

/// Serializes [record] to its JSONL line, externalizing inline image
/// payloads into the registry beside [filePath].
///
/// Records without inline images encode exactly as before (the fast
/// path). Inline image blocks become `imageRef` blocks; their bytes land
/// as registry blobs first (deduped by sha + size). ANY registry failure
/// falls back to the legacy inline line — persistence is never blocked
/// by registry IO, and a partially transformed map is never written (the
/// fallback re-encodes from the record itself). A `session-image://`
/// block whose sha is not a valid content address degrades to the
/// unavailable note — crafted refs never re-enter a ledger.
Future<String> encodeRecordLine(
  SessionRecord record, {
  required FileSystem fs,
  required String filePath,
}) async {
  final json = record.toJson();
  final blocks = inlineImageBlocksOf(json);
  if (blocks.isEmpty) return jsonEncode(json);

  final dir = sessionImageRegistryDir(filePath);
  for (final block in blocks) {
    final data = block['data'] as String;
    if (data.startsWith(imageRefUriScheme)) {
      final sha = data.substring(imageRefUriScheme.length);
      if (!isValidImageRefSha(sha)) {
        // A crafted or corrupted ref degrades at the boundary — it never
        // re-enters a ledger as a ref, never reaches a path join.
        _degradeBlockToNote(block, sha);
        continue;
      }
      // Already externalized (a hydrated-elsewhere record re-appended):
      // normalize to the ref shape without touching the registry.
      block
        ..remove('data')
        ..['type'] = 'imageRef'
        ..['sha'] = sha;
      continue;
    }
    final Uint8List bytes;
    try {
      bytes = base64Decode(data);
    } on FormatException {
      // Undecodable payload: keep it inline — the tolerant shapes win.
      continue;
    }
    final sha = sessionImageSha(bytes);
    final blobPath = sessionImageBlobPath(dir, sha);
    if (!await blobHoldsBytes(fs, blobPath, bytes)) {
      final written = await writeBlobBytes(fs, blobPath, bytes);
      if (!written) return jsonEncode(record.toJson());
    }
    block
      ..remove('data')
      ..['type'] = 'imageRef'
      ..['sha'] = sha
      ..['bytes'] = bytes.length;
  }
  return jsonEncode(json);
}

/// Replaces an untrustworthy image block's JSON map with the degraded
/// note text, in place inside its content list.
void _degradeBlockToNote(Map<String, dynamic> block, String sha) {
  block
    ..clear()
    ..['type'] = 'text'
    ..['text'] = imageRefShaNote(sha);
}

/// The inline `image` blocks of a record JSON map (message records and
/// `custom_message` records), as mutable maps — empty for every other
/// shape. Blocks already carrying a `session-image://` URI are included
/// so they normalize to refs on re-append.
List<Map<String, dynamic>> inlineImageBlocksOf(Map<String, dynamic> json) {
  final blocks = <Map<String, dynamic>>[];
  for (final container in [json['message'], json['content']]) {
    if (container is! Map) continue;
    final content = container['content'];
    if (content is! List) continue;
    for (final block in content) {
      if (block is! Map<String, dynamic>) continue;
      if (block['type'] != 'image') continue;
      if (block['data'] is! String) continue;
      blocks.add(block);
    }
  }
  return blocks;
}

/// Per-open blob cache: sha → base64 payload (null = known-missing or
/// known-corrupt blob, so a bad blob costs one read per open, not one
/// per record).
final class SessionImageBlobCache {
  final Map<String, String?> _bySha = {};

  /// The image's base64 payload, or null when the blob cannot be read OR
  /// does not hash to [sha] — a torn or tampered blob is treated exactly
  /// like a missing one (stays a URI → degrades), never hydrated as
  /// wrong bytes (review round 1).
  Future<String?> read(
    String sha, {
    required FileSystem fs,
    required String filePath,
  }) async {
    if (_bySha.containsKey(sha)) return _bySha[sha];
    _bySha[sha] = await _readVerified(sha, fs, filePath);
    return _bySha[sha];
  }

  Future<String?> _readVerified(
    String sha,
    FileSystem fs,
    String filePath,
  ) async {
    // A sha that is not a content address never reaches a path join.
    if (!isValidImageRefSha(sha)) return null;
    final blob = await fs.readBinaryFile(
      sessionImageBlobPath(sessionImageRegistryDir(filePath), sha),
    );
    final raw = blob.valueOrNull;
    if (raw == null) return null;
    if (sessionImageSha(raw) != sha) return null;
    return base64Encode(raw);
  }

  /// The warmed value for [sha] without IO — null when unknown/missing.
  String? peek(String sha) => _bySha[sha];
}

/// Hydrates the records of one chunk IN PLACE (the entry instances are
/// replaced, offsets and byte counts untouched) — the windowed reader's
/// hook before a chunk's records enter the resident window.
Future<void> hydrateChunkEntries(
  SessionChunk chunk, {
  required FileSystem fs,
  required String filePath,
  SessionImageBlobCache? cache,
}) async {
  final records = [for (final entry in chunk.entries) entry.record];
  final hydrated = await hydrateSessionImageRecords(
    records,
    fs: fs,
    filePath: filePath,
    cache: cache,
  );
  for (var i = 0; i < chunk.entries.length; i++) {
    if (!identical(hydrated[i], chunk.entries[i].record)) {
      final entry = chunk.entries[i];
      chunk.entries[i] = SessionChunkEntry(
        offset: entry.offset,
        bytes: entry.bytes,
        record: hydrated[i],
      );
    }
  }
}

/// Hydrates every `session-image://` image in [entries] back to the real
/// bytes from the registry beside [filePath], replacing the affected
/// records in the list (untouched records keep their instances).
///
/// Blobs resolve once per open through [cache]; a missing blob leaves the
/// URI in place — the request build degrades unresolved refs to an
/// unavailable note, so no consumer ever sees a URI as payload bytes.
Future<List<SessionRecord>> hydrateSessionImageRecords(
  List<SessionRecord> entries, {
  required FileSystem fs,
  required String filePath,
  SessionImageBlobCache? cache,
}) async {
  final blobCache = cache ?? SessionImageBlobCache();
  final plans = <_HydrationPlan>[];
  final pending = <String>{};
  for (var i = 0; i < entries.length; i++) {
    final plan = _HydrationPlan.plan(i, entries[i]);
    if (plan == null) continue;
    plans.add(plan);
    pending.addAll(plan.shas);
  }
  if (plans.isEmpty) return entries;
  for (final sha in pending) {
    await blobCache.read(sha, fs: fs, filePath: filePath);
  }
  for (final plan in plans) {
    final hydrated = plan.apply(blobCache);
    if (hydrated != null) entries[plan.recordIndex] = hydrated;
  }
  return entries;
}

/// One record's unresolved-ref images: the record index, a mutable copy
/// of the content blocks, the shas to warm, and the plan-time rebuild
/// closure for the record's concrete shape.
final class _HydrationPlan {
  _HydrationPlan._(this.recordIndex, this.content, this.shas, this._rebuild);

  final int recordIndex;
  final List<ContentBlock> content;
  final Set<String> shas;
  final SessionRecord Function(List<ContentBlock> hydrated) _rebuild;

  /// The hydration plan for [record], or null when it carries no
  /// unresolved `session-image://` images (or its shape cannot carry
  /// them — an assistant message never plans).
  static _HydrationPlan? plan(int recordIndex, SessionRecord record) {
    final rebuild = _rebuilderFor(record);
    if (rebuild == null) return null;
    final content = _hydratableContent(record);
    if (content == null) return null;
    final shas = _refShas(content);
    if (shas == null) return null;
    return _HydrationPlan._(recordIndex, content, shas, rebuild);
  }

  /// The record's content blocks when they can carry hydrated images,
  /// copied — null for string contents and non-message records.
  static List<ContentBlock>? _hydratableContent(SessionRecord record) {
    final content = switch (record) {
      MessageRecord(
        message: UserMessage(content: final List<ContentBlock> c),
      ) =>
        c,
      MessageRecord(message: ToolResultMessage(content: final c)) => c,
      CustomMessageRecord(content: final List<ContentBlock> c) => c,
      _ => null,
    };
    return content == null ? null : List<ContentBlock>.of(content);
  }

  /// The rebuild closure for [record]'s concrete shape, or null when the
  /// shape cannot carry image refs (assistant messages never plan).
  static SessionRecord Function(List<ContentBlock>)? _rebuilderFor(
    SessionRecord record,
  ) {
    if (record is MessageRecord) {
      final message = record.message;
      if (message is UserMessage) {
        return (blocks) => _userMessageRecord(record, message, blocks);
      }
      if (message is ToolResultMessage) {
        return (blocks) => _toolResultRecord(record, message, blocks);
      }
      return null;
    }
    if (record is CustomMessageRecord) {
      return (blocks) => _customMessageRecord(record, blocks);
    }
    return null;
  }

  static MessageRecord _userMessageRecord(
    MessageRecord record,
    UserMessage message,
    List<ContentBlock> blocks,
  ) => MessageRecord(
    id: record.id,
    parentId: record.parentId,
    timestamp: record.timestamp,
    timestampDegraded: record.timestampDegraded,
    message: UserMessage(content: blocks, timestamp: message.timestamp),
  );

  static MessageRecord _toolResultRecord(
    MessageRecord record,
    ToolResultMessage message,
    List<ContentBlock> blocks,
  ) => MessageRecord(
    id: record.id,
    parentId: record.parentId,
    timestamp: record.timestamp,
    timestampDegraded: record.timestampDegraded,
    message: ToolResultMessage(
      toolCallId: message.toolCallId,
      toolName: message.toolName,
      content: blocks,
      isError: message.isError,
      timestamp: message.timestamp,
    ),
  );

  static CustomMessageRecord _customMessageRecord(
    CustomMessageRecord record,
    List<ContentBlock> blocks,
  ) => CustomMessageRecord(
    id: record.id,
    parentId: record.parentId,
    timestamp: record.timestamp,
    timestampDegraded: record.timestampDegraded,
    customType: record.customType,
    content: blocks,
    display: record.display,
    details: record.details,
  );

  /// The `session-image://` shas of [content], or null when it carries no
  /// ref at all (nothing to plan).
  static Set<String>? _refShas(List<ContentBlock> content) {
    final shas = <String>{};
    for (final block in content) {
      if (block is! ImageContent) continue;
      if (!block.data.startsWith(imageRefUriScheme)) continue;
      shas.add(block.data.substring(imageRefUriScheme.length));
    }
    return shas.isEmpty ? null : shas;
  }

  /// The rebuilt record with every cached ref resolved to real bytes, or
  /// null when nothing resolved (no replacement needed).
  SessionRecord? apply(SessionImageBlobCache cache) {
    var changed = false;
    for (var i = 0; i < content.length; i++) {
      final block = content[i];
      if (block is! ImageContent) continue;
      if (!block.data.startsWith(imageRefUriScheme)) continue;
      final payload = cache.peek(
        block.data.substring(imageRefUriScheme.length),
      );
      if (payload == null) continue;
      content[i] = ImageContent(data: payload, mimeType: block.mimeType);
      changed = true;
    }
    if (!changed) return null;
    return _rebuild(content);
  }
}
