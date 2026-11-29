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
/// The sha is the image's content key — the same hash the per-request
/// image registry (`../agent/image_registry.dart`) derives over
/// `data:<mime>;base64,<payload>` — so dedup and `[Image N]` numbering
/// are identical between an inline (legacy) and an externalized record.
///
/// Registry layout: `<dir-of-session-file>/images/<sha>.bin`, holding the
/// DECODED image bytes. The record carries the sha only — never a path —
/// so refs resolve on every host from the file's own location
/// (registry-relative addressing, the cross-host AC). Duplicate writes
/// dedup by sha; orphaned blobs (session deletion, hard-cap record drops)
/// are inert and reclaimable by a future vacuum.
///
/// Read path: the JSON decode of an `imageRef` block lands as an
/// [ImageContent] carrying a `session-image://<sha>` data URI (see
/// `imageRefDataUri`); the async loaders hydrate those back to the real
/// bytes ([hydrateSessionImageRecords]) so every consumer — projection,
/// providers, expand — sees exactly the image that was attached. A blob
/// that cannot be read stays a URI; the request build degrades it to an
/// unavailable note instead of ever shipping a URI as payload bytes.
///
/// Append path: [encodeRecordLine] writes blobs BEFORE the record line
/// lands (a crash between the two leaves an inert orphan blob, never a
/// dangling ref). A registry write failure falls back to the legacy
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

/// The blob file for [sha] inside [registryDir].
String sessionImageBlobPath(String registryDir, String sha) =>
    '$registryDir/$sha.bin';

/// The content key of an inline image payload — the same hash the
/// per-request registry uses, so dedup and `[Image N]` numbering agree
/// across inline and externalized records.
String sessionImageSha(String mimeType, String base64Data) =>
    sha256.convert(utf8.encode('data:$mimeType;base64,$base64Data')).toString();

/// Serializes [record] to its JSONL line, externalizing inline image
/// payloads into the registry beside [filePath].
///
/// Records without inline images encode exactly as before (the fast
/// path). Inline image blocks become `imageRef` blocks; their bytes land
/// as registry blobs first (deduped by sha). ANY registry failure falls
/// back to the legacy inline line — persistence is never blocked by
/// registry IO, and a partially transformed map is never written (the
/// fallback re-encodes from the record itself).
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
      // Already externalized (a hydrated-elsewhere record re-appended):
      // normalize to the ref shape without touching the registry.
      block
        ..remove('data')
        ..['type'] = 'imageRef'
        ..['sha'] = data.substring(imageRefUriScheme.length);
      continue;
    }
    final mimeType = block['mimeType'] as String? ?? '';
    final Uint8List bytes;
    final String sha;
    try {
      bytes = base64Decode(data);
      sha = sessionImageSha(mimeType, data);
    } on FormatException {
      // Undecodable payload: keep it inline — the tolerant shapes win.
      continue;
    }
    final blobPath = sessionImageBlobPath(dir, sha);
    final exists = await fs.exists(blobPath);
    if (exists.valueOrNull != true) {
      final created = await fs.createDir(dir, recursive: true);
      if (created.isErr) return jsonEncode(record.toJson());
      final written = await fs.writeBinaryFile(blobPath, bytes);
      if (written.isErr) return jsonEncode(record.toJson());
    }
    block
      ..remove('data')
      ..['type'] = 'imageRef'
      ..['sha'] = sha
      ..['bytes'] = bytes.length;
  }
  return jsonEncode(json);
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

/// Per-open blob cache: sha → base64 payload (null = known-missing blob,
/// so a lost blob costs one read per open, not one per record).
final class SessionImageBlobCache {
  final Map<String, String?> _bySha = {};

  /// The image's base64 payload, or null when the blob cannot be read.
  Future<String?> read(
    String sha, {
    required FileSystem fs,
    required String filePath,
  }) async {
    if (_bySha.containsKey(sha)) return _bySha[sha];
    final blob = await fs.readBinaryFile(
      sessionImageBlobPath(sessionImageRegistryDir(filePath), sha),
    );
    final raw = blob.valueOrNull;
    final data = raw == null ? null : base64Encode(raw);
    _bySha[sha] = data;
    return data;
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
/// of the content blocks, and the shas to warm.
final class _HydrationPlan {
  _HydrationPlan._(this.recordIndex, this.record, this.content, this.shas);

  final int recordIndex;
  final SessionRecord record;
  final List<ContentBlock> content;
  final Set<String> shas;

  /// The hydration plan for [record], or null when it carries no
  /// unresolved `session-image://` images.
  static _HydrationPlan? plan(int recordIndex, SessionRecord record) {
    List<ContentBlock>? content;
    if (record is MessageRecord) {
      final message = record.message;
      if (message is UserMessage && message.content is List<ContentBlock>) {
        content = List<ContentBlock>.of(message.content as List<ContentBlock>);
      } else if (message is ToolResultMessage) {
        content = List<ContentBlock>.of(message.content);
      }
    } else if (record is CustomMessageRecord &&
        record.content is List<ContentBlock>) {
      content = List<ContentBlock>.of(record.content as List<ContentBlock>);
    }
    if (content == null) return null;
    final shas = <String>{};
    var hasRef = false;
    for (final block in content) {
      if (block is! ImageContent) continue;
      if (!block.data.startsWith(imageRefUriScheme)) continue;
      hasRef = true;
      shas.add(block.data.substring(imageRefUriScheme.length));
    }
    if (!hasRef) return null;
    return _HydrationPlan._(recordIndex, record, content, shas);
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
    return switch (record) {
      MessageRecord(
        :final message,
        :final id,
        :final parentId,
        :final timestamp,
        :final timestampDegraded,
      ) =>
        MessageRecord(
          id: id,
          parentId: parentId,
          timestamp: timestamp,
          timestampDegraded: timestampDegraded,
          message: switch (message) {
            UserMessage(:final timestamp) => UserMessage(
              content: content,
              timestamp: timestamp,
            ),
            ToolResultMessage(
              :final toolCallId,
              :final toolName,
              :final isError,
              :final timestamp,
            ) =>
              ToolResultMessage(
                toolCallId: toolCallId,
                toolName: toolName,
                content: content,
                isError: isError,
                timestamp: timestamp,
              ),
            // Assistant messages never carry image refs.
            _ => message,
          },
        ),
      CustomMessageRecord(
        :final customType,
        :final display,
        :final details,
        :final id,
        :final parentId,
        :final timestamp,
        :final timestampDegraded,
      ) =>
        CustomMessageRecord(
          id: id,
          parentId: parentId,
          timestamp: timestamp,
          timestampDegraded: timestampDegraded,
          customType: customType,
          content: content,
          display: display,
          details: details,
        ),
      _ => null,
    };
  }
}
