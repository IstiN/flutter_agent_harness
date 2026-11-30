/// The `web_fetch` full-page artifact (gh-2555): when the cleaned extraction
/// answer is not enough, the agent can request the FULL page capture —
/// `full: true` (complete page HTML) or `full: "zip"` (page.html + bounded
/// assets + an `index.json` manifest) — stored into the session sandbox file
/// storage (the same place generated media lives). The tool result carries
/// only the file reference (path, byte size, media type), never the body:
/// the agent then navigates the artifact with the existing file tools
/// (chunked `read` selectors, zip `path:member` reads).
///
/// Honesty rules (never silent truncation): the byte cap counts RAW bytes
/// (multi-MB inline base64 and multi-byte UTF-8 included); a page above the
/// cap fails with an explicit `too_large` error naming cap and actual size
/// and stores NOTHING; storage failures (sandbox quota exhausted) surface as
/// explicit errors telling the agent to clean up first. The default
/// extraction path shares no code with the capture branch — calls without
/// `full` behave exactly as before.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:http/http.dart' as http;

import '../agent/agent_loop.dart' show ToolExecutionResult;
import '../cancel_token.dart' show CancelToken;
import '../env/execution_env.dart';
import 'host_gateway.dart' show postHostFullCaptureJson;
import 'providers.dart' show webSearchUserAgent;
import 'web_search_tool.dart' show WebSearchConfig;

/// How far past the cap a too-large stream is DRAINED (counting, never
/// retaining) to learn the honest actual size; past this bound the error
/// reports "at least" instead of burning unbounded bandwidth.
const fullCaptureDrainSlackBytes = 1 << 20;

/// Sandbox directory for full-page captures (inside the media dir so the
/// artifact lives where generated media lives; session-scoped by the env
/// root like every sandbox file).
const webCaptureDir = 'generated/web_fetch';

final Random _captureNameRandom = Random.secure();

/// What the `full` argument asked for.
enum WebFullCaptureMode {
  /// Default extraction path (no `full` argument) — unchanged behavior.
  none,

  /// `full: true` — the complete page HTML as a sandbox artifact.
  html,

  /// `full: "zip"` — page.html + bounded assets + index.json manifest.
  zip,
}

/// Parses the `full` tool argument. `null`/`false` → none, `true` → html,
/// `"zip"` → zip; anything else is a tool error naming the allowed values.
WebFullCaptureMode parseWebFullCaptureMode(Object? value) {
  if (value == null || value == false) return WebFullCaptureMode.none;
  if (value == true) return WebFullCaptureMode.html;
  if (value is String) {
    switch (value.trim().toLowerCase()) {
      case '':
      case 'false':
      case 'none':
        return WebFullCaptureMode.none;
      case 'true':
      case 'html':
        return WebFullCaptureMode.html;
      case 'zip':
        return WebFullCaptureMode.zip;
    }
  }
  throw StateError(
    'Invalid "full" value: $value (expected true for the complete page '
    'HTML, or "zip" for page.html + manifest + bounded assets)',
  );
}

/// A page above the full-capture cap (gh-2555 AC3): names the cap and the
/// actual size; no artifact is stored.
final class WebFullCaptureTooLarge implements Exception {
  const WebFullCaptureTooLarge({
    required this.url,
    required this.limitBytes,
    required this.actualBytes,
    required this.actualExact,
  });

  /// The requested URL.
  final Uri url;

  /// The full-capture byte cap.
  final int limitBytes;

  /// The actual page size in bytes ("at least" this when [actualExact] is
  /// false — the stream was abandoned after the bounded drain).
  final int actualBytes;

  /// Whether [actualBytes] is the exact page size (false past the bounded
  /// drain).
  final bool actualExact;

  @override
  String toString() {
    final size = actualExact
        ? '$actualBytes bytes'
        : 'at least $actualBytes bytes';
    return 'Full capture of $url is too large: $size exceeds the '
        '$limitBytes-byte cap; no artifact was stored.';
  }
}

/// Sandbox storage failure (gh-2555 E4): explicit, with the cleanup
/// guidance — never a fake reference.
final class WebCaptureStoreError implements Exception {
  const WebCaptureStoreError(this.message);

  final String message;

  @override
  String toString() => message;
}

/// One complete page capture: raw bytes plus the addressing the reference
/// line needs.
final class WebFullCapture {
  const WebFullCapture({
    required this.url,
    required this.finalUrl,
    required this.contentType,
    required this.bytes,
  });

  /// The originally requested URL.
  final Uri url;

  /// The URL after redirects (same as [url] when none).
  final Uri finalUrl;

  /// Lowercased MIME type without parameters (empty when unknown).
  final String contentType;

  /// The COMPLETE page bytes.
  final Uint8List bytes;
}

/// One page asset for the zip tier (host-provided; the stock path cannot
/// enumerate assets and ships page.html + manifest only).
final class WebCaptureAsset {
  const WebCaptureAsset({
    required this.url,
    required this.contentType,
    required this.bytes,
  });

  final Uri url;
  final String contentType;
  final Uint8List bytes;
}

/// A built zip capture: the archive bytes plus the manifest that went into
/// `index.json` (also summarized in the tool result reference).
final class WebCaptureZip {
  const WebCaptureZip({required this.bytes, required this.manifest});

  final Uint8List bytes;
  final Map<String, dynamic> manifest;

  /// Included asset count (page.html + index.json excluded).
  int get assetCount => (manifest['assets'] as List).length;

  /// Dropped asset count.
  int get droppedCount => (manifest['dropped_assets'] as List).length;
}

/// Fetches the COMPLETE page as RAW bytes with an honest byte cap: bytes
/// are retained only while under [maxBytes]; crossing it drains a bounded
/// slack ([fullCaptureDrainSlackBytes]) to learn the real size and throws
/// [WebFullCaptureTooLarge]. HTTP failures and transport errors keep the
/// stock fetch error contract (gh-2555 E1) — nothing is stored on any
/// failure path.
Future<WebFullCapture> fetchStockFullCapture({
  required http.Client client,
  required Uri uri,
  required Duration timeout,
  required int maxBytes,
}) async {
  final request = http.Request('GET', uri)
    ..followRedirects = true
    ..maxRedirects = 5
    ..headers.addAll({
      'User-Agent': webSearchUserAgent,
      'Accept':
          'text/html,application/xhtml+xml,application/xml;q=0.9,'
          'text/plain;q=0.8,*/*;q=0.5',
      'Accept-Language': 'en-US,en;q=0.5',
    });
  final response = await client.send(request).timeout(timeout);
  if (response.statusCode >= 400) {
    throw StateError('Failed to fetch $uri: HTTP ${response.statusCode}');
  }
  final rawContentType = response.headers['content-type'] ?? '';
  final contentType = rawContentType.split(';').first.trim().toLowerCase();

  final chunks = BytesBuilder(copy: false);
  var retained = 0;
  var streamed = 0;
  var overCap = false;
  var exact = true;
  try {
    await for (final chunk in response.stream.timeout(timeout)) {
      streamed += chunk.length;
      if (overCap) {
        // Drain: count only, never retain — and stay BOUNDED: past the
        // slack the read is abandoned and the error reports "at least"
        // instead of pulling a multi-GB body just to count it.
        if (streamed > maxBytes + fullCaptureDrainSlackBytes) {
          exact = false;
          break;
        }
        continue;
      }
      if (retained + chunk.length > maxBytes) {
        // Cap crossed mid-chunk: switch to drain-counting. The retained
        // bytes are DISCARDED (no partial artifact can ever be stored) and
        // the throw happens after the drain settles or aborts.
        overCap = true;
        continue;
      }
      chunks.add(chunk);
      retained += chunk.length;
    }
  } on TimeoutException {
    rethrow;
  }
  if (overCap) {
    // The drain is honest but bounded: within the slack the count is the
    // exact size; past it we stop reading and report "at least".
    if (streamed > maxBytes + fullCaptureDrainSlackBytes) {
      streamed = maxBytes + fullCaptureDrainSlackBytes + 1;
      exact = false;
    }
    throw WebFullCaptureTooLarge(
      url: uri,
      limitBytes: maxBytes,
      actualBytes: streamed,
      actualExact: exact,
    );
  }
  final bytes = chunks.takeBytes();
  if (bytes.isEmpty) {
    // An empty 200 body must not degrade into a 0-byte artifact on disk
    // (same honesty rule as the relay path: no empty capture is ever
    // stored — the reference would point at nothing).
    throw StateError(
      'Upstream returned an EMPTY body for the full capture of $uri '
      '— refusing to store an empty artifact',
    );
  }
  return WebFullCapture(
    url: uri,
    finalUrl: response.request?.url ?? uri,
    contentType: contentType,
    bytes: bytes,
  );
}

/// Builds the zip tier (gh-2555 AC5): `page.html` + `index.json` manifest +
/// the included assets. Assets are bounded ([maxAssetBytes] each,
/// [maxTotalAssetsBytes] in total, dropped in asset order) — exceeding a
/// cap DROPS the asset with a manifest note, never the HTML.
WebCaptureZip buildWebCaptureZip({
  required WebFullCapture capture,
  List<WebCaptureAsset> assets = const [],
  required DateTime fetchedAt,
  required int maxAssetBytes,
  required int maxTotalAssetsBytes,
}) {
  final included = <Map<String, dynamic>>[];
  final dropped = <Map<String, dynamic>>[];
  final sizes = <String, int>{'page.html': capture.bytes.length};
  final members = <(String, Uint8List)>[];
  final usedNames = <String>{};
  var totalAssets = 0;
  for (final asset in assets) {
    if (asset.bytes.length > maxAssetBytes) {
      dropped.add({
        'url': asset.url.toString(),
        'bytes': asset.bytes.length,
        'reason': 'per-asset cap of $maxAssetBytes bytes exceeded',
      });
      continue;
    }
    if (totalAssets + asset.bytes.length > maxTotalAssetsBytes) {
      dropped.add({
        'url': asset.url.toString(),
        'bytes': asset.bytes.length,
        'reason': 'total assets cap of $maxTotalAssetsBytes bytes exceeded',
      });
      continue;
    }
    final path = _uniqueAssetPath(asset, usedNames);
    usedNames.add(path);
    totalAssets += asset.bytes.length;
    sizes[path] = asset.bytes.length;
    members.add((path, asset.bytes));
    included.add({
      'path': path,
      'url': asset.url.toString(),
      'content_type': asset.contentType,
      'bytes': asset.bytes.length,
    });
  }

  final manifest = <String, dynamic>{
    'url': capture.url.toString(),
    'final_url': capture.finalUrl.toString(),
    'fetched_at': fetchedAt.toUtc().toIso8601String(),
    'media_type': capture.contentType.isEmpty
        ? 'text/html'
        : capture.contentType,
    'sizes': sizes,
    'assets': included,
    'dropped_assets': dropped,
  };
  final manifestBytes = utf8.encode(jsonEncode(manifest));

  final archive = Archive()
    ..addFile(ArchiveFile.bytes('page.html', capture.bytes))
    ..addFile(ArchiveFile.bytes('index.json', manifestBytes));
  for (final (path, bytes) in members) {
    archive.addFile(ArchiveFile.bytes(path, bytes));
  }
  return WebCaptureZip(
    bytes: Uint8List.fromList(ZipEncoder().encode(archive)),
    manifest: manifest,
  );
}

/// Picks a collision-free `assets/<name>` path for [asset]: the sanitized
/// URL basename plus a content-type-derived extension, de-duplicated with
/// numeric suffixes (two CDNs serving `main.css` must both land).
String _uniqueAssetPath(WebCaptureAsset asset, Set<String> used) {
  final segment = asset.url.path
      .split('/')
      .where((s) => s.isNotEmpty)
      .lastOrNull;
  final sanitized = (segment ?? '')
      .replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_')
      .replaceAll(RegExp(r'^\.+'), '_');
  final base = sanitized.isEmpty ? 'asset' : sanitized;
  final dotted = base.contains('.')
      ? base
      : '$base${_extensionFor(asset.contentType)}';
  if (!used.contains('assets/$dotted')) return 'assets/$dotted';
  final dot = dotted.lastIndexOf('.');
  final stem = dot <= 0 ? dotted : dotted.substring(0, dot);
  final ext = dot <= 0 ? '' : dotted.substring(dot);
  var index = 2;
  while (used.contains('assets/$stem-$index$ext')) {
    index++;
  }
  return 'assets/$stem-$index$ext';
}

/// File extension for an asset content type (fallback `.bin`).
String _extensionFor(String contentType) {
  const byType = {
    'text/css': '.css',
    'text/javascript': '.js',
    'application/javascript': '.js',
    'application/x-javascript': '.js',
    'application/json': '.json',
    'text/plain': '.txt',
    'image/png': '.png',
    'image/jpeg': '.jpg',
    'image/gif': '.gif',
    'image/webp': '.webp',
    'image/svg+xml': '.svg',
    'application/pdf': '.pdf',
  };
  return byType[contentType.toLowerCase()] ?? '.bin';
}

/// Stores capture bytes into the session sandbox under [webCaptureDir] with
/// a unique per-capture name (gh-2555 E2: repeated captures never
/// overwrite an earlier artifact). Returns the sandbox-relative path.
Future<String> storeWebCapture(
  ExecutionEnv env,
  Uint8List bytes, {
  required String extension,
}) async {
  // dart2js: shifts are 32-bit — spell the random bound literally (issue
  // #1074 pattern from the media tools).
  final unique =
      DateTime.now().microsecondsSinceEpoch.toRadixString(36) +
      _captureNameRandom.nextInt(0xFFFFFFFF).toRadixString(36);
  final rel =
      '$webCaptureDir/web_capture_'
      '${DateTime.now().millisecondsSinceEpoch}_$unique.$extension';
  final written = await env.writeBinaryFile(rel, bytes);
  if (written.isErr) {
    throw WebCaptureStoreError(
      'failed to store the full capture at $rel: '
      '${written.errorOrNull}; the session sandbox may be full — clean up '
      'old files (e.g. under generated/) and retry',
    );
  }
  return rel;
}

/// Serializes the artifact reference (gh-2555 AC1): path, byte size, media
/// type — never the body — plus the chunked-read steering (E5).
ToolExecutionResult webFullCaptureResult({
  required String path,
  required int byteCount,
  required String mediaType,
  required Uri url,
  required Uri finalUrl,
  bool isZip = false,
  int assetCount = 0,
  int droppedCount = 0,
  bool relayPackagedZip = false,
}) {
  final redirect = finalUrl == url ? '' : '; final URL $finalUrl';
  final buffer = StringBuffer(
    'Stored full capture of $url to $path '
    '($byteCount bytes, $mediaType$redirect).',
  );
  if (isZip) {
    buffer.write(
      relayPackagedZip
          ? '\nMembers: packaged by the relay — read `path:index.json` '
                'inside the zip first if present.'
          : '\nMembers: page.html + index.json manifest'
                '${assetCount > 0 ? ' + $assetCount asset(s)' : ''}'
                '${droppedCount > 0 ? ' ($droppedCount oversized asset(s) '
                          'dropped — see the manifest)' : ''}.',
    );
  }
  buffer.write(
    '\nInspect it with read (use offset/limit selectors to page through '
    'the file in chunks — never print the whole artifact into context)'
    '${isZip ? '; read members inside the zip as `read $path:index.json` '
              '(the manifest) and `read $path:page.html`' : ''}.',
  );
  return ToolExecutionResult.text(buffer.toString());
}

/// Runs one `full` capture end-to-end: fetch (host gateway first, stock
/// client otherwise), zip packaging for the zip tier, sandbox storage, and
/// the reference-only result. Every failure path stores nothing.
Future<ToolExecutionResult> executeWebFullCapture(
  WebSearchConfig config,
  ExecutionEnv env,
  Uri uri,
  WebFullCaptureMode mode,
  http.Client gatedClient,
  CancelToken? cancelToken,
) async {
  cancelToken?.throwIfCancelled();
  final WebFullCapture capture;
  var assets = const <WebCaptureAsset>[];
  var relayZip = false;
  Uint8List? zipBytes;
  if (config.hostFetchUrl != null) {
    final relay = await fetchHostFullCapture(config, uri, mode, cancelToken);
    if (relay.zipBytes != null) {
      relayZip = true;
      zipBytes = relay.zipBytes;
      capture = relay.capture;
    } else {
      capture = relay.capture;
      assets = relay.assets;
    }
  } else {
    capture = await fetchStockFullCapture(
      client: gatedClient,
      uri: uri,
      timeout: config.timeout,
      maxBytes: config.maxFullCaptureBytes,
    );
  }

  cancelToken?.throwIfCancelled();
  if (relayZip && zipBytes != null) {
    final stored = zipBytes;
    final path = await storeWebCapture(env, stored, extension: 'zip');
    return webFullCaptureResult(
      path: path,
      byteCount: stored.length,
      mediaType: 'application/zip',
      url: uri,
      finalUrl: uri,
      isZip: true,
      relayPackagedZip: true,
    );
  }
  if (mode == WebFullCaptureMode.zip) {
    final zip = buildWebCaptureZip(
      capture: capture,
      assets: assets,
      fetchedAt: DateTime.now(),
      maxAssetBytes: config.maxZipAssetBytes,
      maxTotalAssetsBytes: config.maxZipTotalAssetsBytes,
    );
    final path = await storeWebCapture(env, zip.bytes, extension: 'zip');
    return webFullCaptureResult(
      path: path,
      byteCount: zip.bytes.length,
      mediaType: 'application/zip',
      url: capture.url,
      finalUrl: capture.finalUrl,
      isZip: true,
      assetCount: zip.assetCount,
      droppedCount: zip.droppedCount,
    );
  }
  final path = await storeWebCapture(env, capture.bytes, extension: 'html');
  return webFullCaptureResult(
    path: path,
    byteCount: capture.bytes.length,
    mediaType: capture.contentType.isEmpty ? 'text/html' : capture.contentType,
    url: capture.url,
    finalUrl: capture.finalUrl,
  );
}

/// What a relay full capture returned: either a harness-usable capture
/// (+ optional assets for the zip tier) or a relay-packaged zip.
final class HostFullCaptureReply {
  const HostFullCaptureReply({
    required this.capture,
    this.assets = const [],
    this.zipBytes,
  });

  final WebFullCapture capture;
  final List<WebCaptureAsset> assets;

  /// Set when the relay packaged the zip itself (`zip_base64`).
  final Uint8List? zipBytes;
}

/// Fetches a full capture through the host gateway (gh-2555 backend split):
/// `POST {url, full: <mode>}` → the relay returns the COMPLETE page
/// (post-chromium-render on the rebox path) — as `body` text, `body_base64`
/// bytes, or a relay-packaged `zip_base64`. Harness-side cap enforcement
/// mirrors the relay's own (both sides, honest errors); a `truncated` body
/// on a full capture is refused — partial bytes are never stored (AC3/E1).
Future<HostFullCaptureReply> fetchHostFullCapture(
  WebSearchConfig config,
  Uri uri,
  WebFullCaptureMode mode,
  CancelToken? cancelToken,
) async {
  assert(config.hostFetchUrl != null, 'host gateway only');
  final response = await postHostFullCaptureJson(config, {
    'url': uri.toString(),
    'full': mode == WebFullCaptureMode.zip ? 'zip' : true,
  }, cancelToken);
  final zipField = _base64Bytes(response['zip_base64']);
  if (zipField != null) {
    return HostFullCaptureReply(
      capture: WebFullCapture(
        url: uri,
        finalUrl: _finalUrlOf(response, uri),
        contentType: _contentTypeOf(response),
        bytes: zipField,
      ),
      zipBytes: zipField,
    );
  }
  final bytes =
      _base64Bytes(response['body_base64']) ?? utf8.encode(_bodyText(response));
  if (!_bodyFieldPresent(response)) {
    // A malformed 200 without any body field must not degrade into an
    // EMPTY artifact on disk (same honesty rule as E1: no empty/partial
    // capture is ever stored).
    throw StateError(
      'Host returned no body for the full capture of $uri '
      '(expected "body", "body_base64", or "zip_base64")',
    );
  }
  if (bytes.isEmpty) {
    // Present-but-empty variants (INVALID body_base64 whose FormatException
    // was swallowed, `body: ''`) must not store a 0-byte artifact either:
    // the reference would point at an EMPTY capture while reporting
    // success (same honesty rule as E1).
    throw StateError(
      'Host returned an EMPTY body for the full capture of $uri '
      '— refusing to store an empty artifact',
    );
  }
  if (response['truncated'] == true) {
    throw StateError(
      'Host returned a TRUNCATED body for the full capture of $uri '
      '(${bytes.length} bytes) — refusing to store partial bytes; '
      'retry later or use the default cleaned fetch',
    );
  }
  if (bytes.length > config.maxFullCaptureBytes) {
    throw WebFullCaptureTooLarge(
      url: uri,
      limitBytes: config.maxFullCaptureBytes,
      actualBytes: bytes.length,
      actualExact: true,
    );
  }
  final assets = <WebCaptureAsset>[];
  final rawAssets = response['assets'];
  if (rawAssets is List) {
    for (final entry in rawAssets) {
      if (entry is! Map) continue;
      final assetUrl = Uri.tryParse(_safeString(entry['url']) ?? '');
      assets.add(
        WebCaptureAsset(
          url: assetUrl ?? uri,
          contentType: _contentTypeOf(entry),
          bytes:
              _base64Bytes(entry['body_base64']) ??
              utf8.encode(_bodyText(entry)),
        ),
      );
    }
  }
  return HostFullCaptureReply(
    capture: WebFullCapture(
      url: uri,
      finalUrl: _finalUrlOf(response, uri),
      contentType: _contentTypeOf(response),
      bytes: bytes,
    ),
    assets: assets,
  );
}

String _bodyText(Map<Object?, Object?> response) =>
    _safeString(response['body']) ?? '';

/// Whether the relay answered with ANY body field (a 200 missing all of
/// them is a malformed full-capture reply, never an empty page).
bool _bodyFieldPresent(Map<Object?, Object?> response) =>
    _safeString(response['body']) != null ||
    _safeString(response['body_base64']) != null ||
    _safeString(response['zip_base64']) != null;

String? _safeString(Object? value) => value is String ? value : null;

String _contentTypeOf(Map<Object?, Object?> response) =>
    (_safeString(response['content_type']) ?? '')
        .split(';')
        .first
        .trim()
        .toLowerCase();

Uri _finalUrlOf(Map<Object?, Object?> response, Uri fallback) =>
    Uri.tryParse(_safeString(response['url']) ?? '') ?? fallback;

Uint8List? _base64Bytes(Object? value) {
  final text = _safeString(value);
  if (text == null || text.isEmpty) return null;
  try {
    return base64.decode(text);
  } on FormatException {
    return null;
  }
}
