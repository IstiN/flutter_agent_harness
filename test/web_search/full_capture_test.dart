/// Tests for the gh-2555 `web_fetch` full-page artifact: `full: true` stores
/// the COMPLETE page HTML into the session sandbox and returns only a file
/// reference (path + byte size, no inline body); `full: "zip"` packages
/// page.html + a bounded asset set + an index.json manifest; the size cap
/// fails honestly (no partial file); default calls stay byte-identical.
///
/// Coverage map (ticket AC/UT/IT/E numbering):
/// - UT-*: mode parsing, zip/manifest packaging, size-cap arithmetic,
///   reference serialization.
/// - IT-1..4: tool+store integration with fake backends — full capture,
///   cap error, navigation via the existing `read` tool, cross-session
///   authz.
/// - E1..E5: upstream error contract, distinct paths per capture, honest
///   byte counting for multi-MB base64 pages, quota-exhausted wording,
///   chunked-read steering in the tool description.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart' as http_testing;
import 'package:test/test.dart';

String _textOf(ToolExecutionResult result) =>
    result.content.whereType<TextContent>().map((b) => b.text).join();

/// A page whose interesting content sits at the very END (proves no
/// truncation: AC2).
String _longPage({required int fillerBytes, String marker = 'END-MARKER-42'}) {
  final filler = 'a' * fillerBytes;
  return '<!DOCTYPE html>\n'
      '<html>\n'
      '<head><title>Full Capture</title></head>\n'
      '<body>\n'
      '<p>$filler</p>\n'
      '<p>$marker</p>\n'
      '</body>\n'
      '</html>\n';
}

/// Fake client answering streamed byte chunks (the full capture reads RAW
/// bytes, so the fake must control chunking).
http.Client _streamClient(
  Future<http.StreamedResponse> Function(
    http.BaseRequest request,
    http.ByteStream bodyStream,
  )
  handler,
) => http_testing.MockClient.streaming(handler);

http.Client _jsonClient(
  Map<String, http.Response Function(http.BaseRequest)> routes,
) => http_testing.MockClient((request) async {
  final route = routes['${request.url.host}${request.url.path}'];
  if (route == null) return http.Response('not found', 404);
  return route(request);
});

MemoryExecutionEnv _env() => MemoryExecutionEnv(cwd: '/session-sandbox');

void main() {
  group('UT: full-capture mode parsing', () {
    test('absent, null and false mean the default extraction path', () {
      expect(parseWebFullCaptureMode(null), WebFullCaptureMode.none);
      expect(parseWebFullCaptureMode(false), WebFullCaptureMode.none);
    });

    test('true means the html artifact', () {
      expect(parseWebFullCaptureMode(true), WebFullCaptureMode.html);
    });

    test('"zip" means the zip artifact', () {
      expect(parseWebFullCaptureMode('zip'), WebFullCaptureMode.zip);
    });

    test('unknown values fail naming the allowed ones', () {
      expect(
        () => parseWebFullCaptureMode('crawl'),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('zip'),
          ),
        ),
      );
      expect(() => parseWebFullCaptureMode(42), throwsA(isA<StateError>()));
    });
  });

  group('UT: stock full-capture fetch (honest byte cap)', () {
    test('under the cap: complete raw bytes come back', () async {
      final body = _longPage(fillerBytes: 1000);
      final client = _streamClient(
        (request, _) async => http.StreamedResponse(
          Stream.value(utf8.encode(body)),
          200,
          headers: {'content-type': 'text/html; charset=utf-8'},
        ),
      );
      final capture = await fetchStockFullCapture(
        client: client,
        uri: Uri.parse('https://example.com/page'),
        timeout: const Duration(seconds: 5),
        maxBytes: 1 << 20,
      );
      expect(utf8.decode(capture.bytes), body);
      expect(capture.contentType, 'text/html');
      expect(capture.finalUrl, Uri.parse('https://example.com/page'));
    });

    test('over the cap: error names the cap AND the actual size', () async {
      final body = _longPage(fillerBytes: 4096);
      final client = _streamClient(
        (request, _) async => http.StreamedResponse(
          Stream.value(utf8.encode(body)),
          200,
          headers: {'content-type': 'text/html'},
        ),
      );
      const cap = 2048;
      await expectLater(
        fetchStockFullCapture(
          client: client,
          uri: Uri.parse('https://example.com/big'),
          timeout: const Duration(seconds: 5),
          maxBytes: cap,
        ),
        throwsA(
          isA<WebFullCaptureTooLarge>()
              .having((e) => e.limitBytes, 'limit', cap)
              .having((e) => e.actualBytes, 'actual', utf8.encode(body).length)
              .having((e) => e.actualExact, 'exact', isTrue),
        ),
      );
    });

    test(
      'beyond cap + drain slack: "at least" wording, bounded work',
      () async {
        final overCap = List<int>.filled(
          (1 << 20) + (1 << 20) + 4096,
          0x61,
        ); // cap + slack + extra
        final client = _streamClient(
          (request, _) async => http.StreamedResponse(
            Stream.fromIterable([
              overCap.sublist(0, 1 << 20),
              overCap.sublist(1 << 20),
            ]),
            200,
            headers: {'content-type': 'text/html'},
          ),
        );
        await expectLater(
          fetchStockFullCapture(
            client: client,
            uri: Uri.parse('https://example.com/huge'),
            timeout: const Duration(seconds: 5),
            maxBytes: 1 << 20,
          ),
          throwsA(
            isA<WebFullCaptureTooLarge>()
                .having((e) => e.actualExact, 'exact', isFalse)
                .having((e) => e.toString(), 'text', contains('at least')),
          ),
        );
      },
    );

    test('E3: multi-byte UTF-8 counts by BYTES, not characters', () async {
      // 1000 three-byte chars = 3000 bytes but only 1000 characters — a
      // character-based cap check would miss this page.
      final page = '<html><body><p>${'€' * 1000}</p></body></html>';
      final bytes = utf8.encode(page);
      expect(bytes.length, greaterThan(page.length));
      final client = _streamClient(
        (request, _) async => http.StreamedResponse(
          Stream.value(bytes),
          200,
          headers: {'content-type': 'text/html'},
        ),
      );
      await expectLater(
        fetchStockFullCapture(
          client: client,
          uri: Uri.parse('https://example.com/utf8'),
          timeout: const Duration(seconds: 5),
          maxBytes: 2048,
        ),
        throwsA(
          isA<WebFullCaptureTooLarge>().having(
            (e) => e.actualBytes,
            'actual',
            bytes.length,
          ),
        ),
      );
    });

    test('E1: upstream HTTP error keeps the fetch error contract', () async {
      final client = _streamClient(
        (request, _) async => http.StreamedResponse(
          Stream.value(utf8.encode('backend exploded')),
          502,
          headers: {'content-type': 'text/plain'},
        ),
      );
      await expectLater(
        fetchStockFullCapture(
          client: client,
          uri: Uri.parse('https://example.com/failing'),
          timeout: const Duration(seconds: 5),
          maxBytes: 1 << 20,
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('HTTP 502'),
          ),
        ),
      );
    });
  });

  group('UT: zip packaging (AC5)', () {
    final capture = WebFullCapture(
      url: Uri.parse('https://example.com/catalog'),
      finalUrl: Uri.parse('https://example.com/catalog?ref=x'),
      contentType: 'text/html',
      bytes: utf8.encode('<html><body>catalog</body></html>'),
    );
    final css = WebCaptureAsset(
      url: Uri.parse('https://example.com/style.css'),
      contentType: 'text/css',
      bytes: utf8.encode('body{}'),
    );
    final js = WebCaptureAsset(
      url: Uri.parse('https://cdn.example.com/app.js'),
      contentType: 'application/javascript',
      bytes: utf8.encode('console.log(1)'),
    );

    WebCaptureZip build(List<WebCaptureAsset> assets) => buildWebCaptureZip(
      capture: capture,
      assets: assets,
      fetchedAt: DateTime.utc(2026, 11, 30, 12, 0, 0),
      maxAssetBytes: 512 * 1024,
      maxTotalAssetsBytes: 2 * 1024 * 1024,
    );

    Map<String, dynamic> manifestOf(WebCaptureZip zip) =>
        jsonDecode(
              utf8.decode(
                ZipDecoder()
                        .decodeBytes(zip.bytes)
                        .files
                        .firstWhere((f) => f.name == 'index.json')
                        .content
                    as List<int>,
              ),
            )
            as Map<String, dynamic>;

    test(
      'manifest carries url/final_url/fetched_at and correct member sizes',
      () {
        final zip = build([css, js]);
        final manifest = manifestOf(zip);
        expect(manifest['url'], 'https://example.com/catalog');
        expect(manifest['final_url'], 'https://example.com/catalog?ref=x');
        expect(manifest['fetched_at'], '2026-11-30T12:00:00.000Z');
        final sizes = manifest['sizes'] as Map<String, dynamic>;
        expect(sizes['page.html'], capture.bytes.length);
        expect(sizes['assets/style.css'], css.bytes.length);
        expect(sizes['assets/app.js'], js.bytes.length);
      },
    );

    test('zip contains page.html and both assets with exact bytes', () {
      final zip = build([css, js]);
      final decoded = ZipDecoder().decodeBytes(zip.bytes);
      final names = decoded.files.map((f) => f.name).toSet();
      expect(names, containsAll(['page.html', 'index.json']));
      expect(
        utf8.decode(
          decoded.files.firstWhere((f) => f.name == 'page.html').content
              as List<int>,
        ),
        utf8.decode(capture.bytes),
      );
      expect(names, containsAll(['assets/style.css', 'assets/app.js']));
    });

    test('oversized asset is DROPPED with a manifest note, html survives', () {
      final huge = WebCaptureAsset(
        url: Uri.parse('https://example.com/video.png'),
        contentType: 'image/png',
        bytes: Uint8List.fromList(List.filled(600 * 1024, 1)),
      );
      final zip = build([huge, css]);
      final manifest = manifestOf(zip);
      final dropped = (manifest['dropped_assets'] as List).cast<Map>();
      expect(dropped, hasLength(1));
      expect(dropped.single['url'], 'https://example.com/video.png');
      expect(dropped.single['reason'], contains('per-asset'));
      final sizes = manifest['sizes'] as Map<String, dynamic>;
      expect(sizes.containsKey('page.html'), isTrue);
      expect(sizes.containsKey('assets/style.css'), isTrue);
      expect(manifest['assets'], hasLength(1));
    });

    test('total-assets cap drops the overflow, keeps earlier assets', () {
      final first = WebCaptureAsset(
        url: Uri.parse('https://example.com/a.css'),
        contentType: 'text/css',
        bytes: Uint8List.fromList(List.filled(600 * 1024, 1)),
      );
      final second = WebCaptureAsset(
        url: Uri.parse('https://example.com/b.css'),
        contentType: 'text/css',
        bytes: Uint8List.fromList(List.filled(600 * 1024, 2)),
      );
      final zip = buildWebCaptureZip(
        capture: capture,
        assets: [first, second],
        fetchedAt: DateTime.utc(2026, 11, 30),
        maxAssetBytes: 700 * 1024, // per-asset cap does NOT bind here
        maxTotalAssetsBytes: 700 * 1024,
      );
      final manifest = manifestOf(zip);
      expect(manifest['assets'], hasLength(1));
      final dropped = (manifest['dropped_assets'] as List).cast<Map>();
      expect(dropped, hasLength(1));
      expect(dropped.single['url'], 'https://example.com/b.css');
      expect(dropped.single['reason'], contains('total'));
    });

    test('duplicate basenames do not collide', () {
      final a = WebCaptureAsset(
        url: Uri.parse('https://a.example.com/main.css'),
        contentType: 'text/css',
        bytes: utf8.encode('.a{}'),
      );
      final b = WebCaptureAsset(
        url: Uri.parse('https://b.example.com/main.css'),
        contentType: 'text/css',
        bytes: utf8.encode('.b{}'),
      );
      final zip = build([a, b]);
      final decoded = ZipDecoder().decodeBytes(zip.bytes);
      final assetNames = decoded.files
          .map((f) => f.name)
          .where((n) => n.startsWith('assets/'))
          .toList();
      expect(assetNames, hasLength(2));
      expect(assetNames.toSet().length, 2);
    });
  });

  group('IT: tool + sandbox store (stock backend)', () {
    test(
      'AC1: full:true stores COMPLETE html, returns reference only',
      () async {
        final env = _env();
        final body = _longPage(fillerBytes: 4000);
        final client = _streamClient(
          (request, _) async => http.StreamedResponse(
            Stream.value(utf8.encode(body)),
            200,
            headers: {'content-type': 'text/html; charset=utf-8'},
          ),
        );
        final tool = webFetchTool(
          env: env,
          config: WebSearchConfig(httpClient: client),
        );
        final result = await tool.execute(
          {'url': 'https://example.com/page', 'full': true},
          null,
          null,
        );
        final text = _textOf(result);
        // Reference only: path + size, never the body.
        expect(
          text,
          matches(RegExp(r'generated/web_fetch/web_capture_\w+\.html')),
        );
        expect(text, contains('${utf8.encode(body).length} bytes'));
        expect(text, isNot(contains('END-MARKER-42')));

        // The stored file IS the complete page.
        final stored = await env.listDir('generated/web_fetch');
        expect(stored.isOk, isTrue);
        final names = stored.valueOrNull!.map((f) => f.name).toList();
        expect(names, hasLength(1));
        final bytes = await env.readBinaryFile(
          'generated/web_fetch/${names.single}',
        );
        expect(utf8.decode(bytes.valueOrNull!), body);
      },
    );

    test(
      'stock backend: empty 200 body stores nothing (no empty artifact)',
      () async {
        final env = _env();
        final client = _streamClient(
          (request, _) async => http.StreamedResponse(
            Stream.value(Uint8List(0)),
            200,
            headers: {'content-type': 'text/html'},
          ),
        );
        final tool = webFetchTool(
          env: env,
          config: WebSearchConfig(httpClient: client),
        );
        await expectLater(
          tool.execute(
            {'url': 'https://example.com/page', 'full': true},
            null,
            null,
          ),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              contains('EMPTY body'),
            ),
          ),
        );
        expect(
          (await env.exists('generated')).valueOrNull,
          anyOf(isFalse, isNull),
        );
      },
    );

    test(
      'AC2: the existing read tool navigates the artifact to the END',
      () async {
        final env = _env();
        final body = _longPage(fillerBytes: 6000);
        final client = _streamClient(
          (request, _) async => http.StreamedResponse(
            Stream.value(utf8.encode(body)),
            200,
            headers: {'content-type': 'text/html'},
          ),
        );
        final tool = webFetchTool(
          env: env,
          config: WebSearchConfig(httpClient: client),
        );
        final result = await tool.execute(
          {'url': 'https://example.com/page', 'full': true},
          null,
          null,
        );
        final path = RegExp(
          r'(generated/web_fetch/\S+\.html)',
        ).firstMatch(_textOf(result))!.group(1)!;

        final reader = readFileTool(env);
        // Chunked read near the end (E5's guidance) finds the end marker.
        final lines = await env.readTextLines(path);
        final lineCount = lines.valueOrNull!.length;
        final tail = await reader.execute(
          {'path': path, 'offset': lineCount - 2},
          null,
          null,
        );
        expect(_textOf(tail), contains('END-MARKER-42'));
      },
    );

    test(
      'AC3: over-cap page fails honestly, NO partial file remains',
      () async {
        final env = _env();
        final body = _longPage(fillerBytes: 4096);
        final client = _streamClient(
          (request, _) async => http.StreamedResponse(
            Stream.value(utf8.encode(body)),
            200,
            headers: {'content-type': 'text/html'},
          ),
        );
        final tool = webFetchTool(
          env: env,
          config: WebSearchConfig(
            httpClient: client,
            maxFullCaptureBytes: 2048,
          ),
        );
        await expectLater(
          tool.execute(
            {'url': 'https://example.com/big', 'full': true},
            null,
            null,
          ),
          throwsA(
            isA<WebFullCaptureTooLarge>()
                .having((e) => e.limitBytes, 'limit', 2048)
                .having(
                  (e) => e.toString(),
                  'text',
                  allOf(
                    contains('2048'),
                    contains('${utf8.encode(body).length}'),
                  ),
                ),
          ),
        );
        // Nothing was stored — the capture directory was never created.
        expect((await env.exists('generated/web_fetch')).valueOrNull, isFalse);
      },
    );

    test('AC4: default calls without full behave as before', () async {
      final client = _jsonClient({
        'example.com/page': (_) => http.Response(
          _longPage(fillerBytes: 100),
          200,
          headers: {'content-type': 'text/html; charset=utf-8'},
        ),
      });
      final tool = webFetchTool(config: WebSearchConfig(httpClient: client));
      final result = await tool.execute(
        {'url': 'https://example.com/page'},
        null,
        null,
      );
      final text = _textOf(result);
      expect(text, startsWith('# Full Capture'));
      expect(text, isNot(contains('generated/web_fetch')));
    });

    test(
      'AC6: another session cannot read the artifact by guessing the path',
      () async {
        final envA = MemoryExecutionEnv(cwd: '/session-a');
        final envB = MemoryExecutionEnv(cwd: '/session-b');
        final client = _streamClient(
          (request, _) async => http.StreamedResponse(
            Stream.value(utf8.encode(_longPage(fillerBytes: 10))),
            200,
            headers: {'content-type': 'text/html'},
          ),
        );
        final tool = webFetchTool(
          env: envA,
          config: WebSearchConfig(httpClient: client),
        );
        final result = await tool.execute(
          {'url': 'https://example.com/page', 'full': true},
          null,
          null,
        );
        final path = RegExp(
          r'(generated/web_fetch/\S+\.html)',
        ).firstMatch(_textOf(result))!.group(1)!;
        // Session B resolves the SAME relative path inside ITS OWN sandbox —
        // the bytes are unreachable.
        final cross = await envB.readBinaryFile(path);
        expect(cross.isErr, isTrue);
        expect((await envB.exists(path)).valueOrNull, anyOf(isFalse, isNull));
      },
    );

    test('E1: upstream 502 with full:true stores nothing', () async {
      final env = _env();
      final client = _streamClient(
        (request, _) async => http.StreamedResponse(
          Stream.value(utf8.encode('nope')),
          502,
          headers: {'content-type': 'text/plain'},
        ),
      );
      final tool = webFetchTool(
        env: env,
        config: WebSearchConfig(httpClient: client),
      );
      await expectLater(
        tool.execute(
          {'url': 'https://example.com/failing', 'full': true},
          null,
          null,
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('502'),
          ),
        ),
      );
      final listing = await env.exists('generated');
      expect(listing.valueOrNull, anyOf(isFalse, isNull));
    });

    test('E2: repeated captures land at DISTINCT paths', () async {
      final env = _env();
      final client = _streamClient(
        (request, _) async => http.StreamedResponse(
          Stream.value(utf8.encode(_longPage(fillerBytes: 10))),
          200,
          headers: {'content-type': 'text/html'},
        ),
      );
      final tool = webFetchTool(
        env: env,
        config: WebSearchConfig(httpClient: client),
      );
      final first = _textOf(
        await tool.execute(
          {'url': 'https://example.com/page', 'full': true},
          null,
          null,
        ),
      );
      final second = _textOf(
        await tool.execute(
          {'url': 'https://example.com/page', 'full': true},
          null,
          null,
        ),
      );
      final pathA = RegExp(
        r'(generated/web_fetch/\S+\.html)',
      ).firstMatch(first)!.group(1)!;
      final pathB = RegExp(
        r'(generated/web_fetch/\S+\.html)',
      ).firstMatch(second)!.group(1)!;
      expect(pathA, isNot(pathB));
      expect((await env.exists(pathA)).valueOrNull, isTrue);
      expect((await env.exists(pathB)).valueOrNull, isTrue);
    });

    test('E4: exhausted storage surfaces an explicit cleanup error', () async {
      final env = _FullEnv();
      final client = _streamClient(
        (request, _) async => http.StreamedResponse(
          Stream.value(utf8.encode(_longPage(fillerBytes: 10))),
          200,
          headers: {'content-type': 'text/html'},
        ),
      );
      final tool = webFetchTool(
        env: env,
        config: WebSearchConfig(httpClient: client),
      );
      await expectLater(
        tool.execute(
          {'url': 'https://example.com/page', 'full': true},
          null,
          null,
        ),
        throwsA(
          isA<Exception>().having(
            (e) => e.toString(),
            'text',
            contains('clean up'),
          ),
        ),
      );
    });

    test(
      'AC5 on the stock path: zip mode ships page.html + manifest',
      () async {
        final env = _env();
        final body = _longPage(fillerBytes: 50);
        final client = _streamClient(
          (request, _) async => http.StreamedResponse(
            Stream.value(utf8.encode(body)),
            200,
            headers: {'content-type': 'text/html; charset=utf-8'},
          ),
        );
        final tool = webFetchTool(
          env: env,
          config: WebSearchConfig(httpClient: client),
        );
        final result = await tool.execute(
          {'url': 'https://example.com/catalog', 'full': 'zip'},
          null,
          null,
        );
        final text = _textOf(result);
        expect(text, matches(RegExp(r'generated/web_fetch/\S+\.zip')));
        expect(text, contains('page.html + index.json manifest'));
        final listing = await env.listDir('generated/web_fetch');
        final bytes = (await env.readBinaryFile(
          'generated/web_fetch/${listing.valueOrNull!.single.name}',
        )).valueOrNull!;
        final decoded = ZipDecoder().decodeBytes(bytes);
        final names = decoded.files.map((f) => f.name).toSet();
        expect(names, {'page.html', 'index.json'});
        final manifest =
            jsonDecode(
                  utf8.decode(
                    decoded.files
                            .firstWhere((f) => f.name == 'index.json')
                            .content
                        as List<int>,
                  ),
                )
                as Map<String, dynamic>;
        expect(manifest['url'], 'https://example.com/catalog');
        expect(
          (manifest['sizes'] as Map)['page.html'],
          utf8.encode(body).length,
        );
        expect(manifest['assets'], isEmpty);
        expect(
          utf8.decode(
            decoded.files.firstWhere((f) => f.name == 'page.html').content
                as List<int>,
          ),
          body,
        );
      },
    );

    test('E5: the description steers to chunked reads', () {
      final tool = webFetchTool(config: WebSearchConfig());
      expect(tool.description, contains('read'));
      final full = tool.parameters['properties']['full'] as Map?;
      expect(full, isNotNull);
      expect(
        (full!['description'] as String).toLowerCase(),
        contains('offset'),
      );
    });
  });

  group('IT: host-gateway full capture', () {
    WebSearchConfig hostConfig(
      http.Client client, {
      int maxFullCaptureBytes = 1 << 20,
    }) => WebSearchConfig(
      httpClient: client,
      hostFetchUrl: Uri.parse('https://relay.example/v1/web/fetch'),
      maxFullCaptureBytes: maxFullCaptureBytes,
    );

    test('AC1/AC2 via relay: complete body stored, full flag sent', () async {
      final env = _env();
      final body = _longPage(fillerBytes: 2000);
      final requests = <http.BaseRequest>[];
      final client = _jsonClient({
        'relay.example/v1/web/fetch': (request) {
          requests.add(request);
          return http.Response(
            jsonEncode({
              'url': 'https://example.com/page',
              'content_type': 'text/html; charset=utf-8',
              'body': body,
              'truncated': false,
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        },
      });
      final tool = webFetchTool(env: env, config: hostConfig(client));
      final result = await tool.execute(
        {'url': 'https://example.com/page', 'full': true},
        null,
        null,
      );
      final text = _textOf(result);
      expect(text, matches(RegExp(r'generated/web_fetch/\S+\.html')));
      expect(text, isNot(contains('END-MARKER-42')));
      final payload =
          jsonDecode((requests.single as http.Request).body)
              as Map<String, dynamic>;
      expect(payload['url'], 'https://example.com/page');
      expect(payload['full'], true);
      final listing = await env.listDir('generated/web_fetch');
      final bytes = await env.readBinaryFile(
        'generated/web_fetch/${listing.valueOrNull!.single.name}',
      );
      expect(utf8.decode(bytes.valueOrNull!), body);
    });

    test('relay base64 body variant stores identical bytes', () async {
      final env = _env();
      final body = _longPage(fillerBytes: 100);
      final client = _jsonClient({
        'relay.example/v1/web/fetch': (_) => http.Response(
          jsonEncode({
            'url': 'https://example.com/page',
            'content_type': 'text/html',
            'body_base64': base64Encode(utf8.encode(body)),
            'truncated': false,
          }),
          200,
        ),
      });
      final tool = webFetchTool(env: env, config: hostConfig(client));
      final result = await tool.execute(
        {'url': 'https://example.com/page', 'full': true},
        null,
        null,
      );
      final path = RegExp(
        r'(generated/web_fetch/\S+\.html)',
      ).firstMatch(_textOf(result))!.group(1)!;
      final bytes = await env.readBinaryFile(path);
      expect(utf8.decode(bytes.valueOrNull!), body);
    });

    test('relay truncated=true on a full capture is an honest error', () async {
      final env = _env();
      final client = _jsonClient({
        'relay.example/v1/web/fetch': (_) => http.Response(
          jsonEncode({
            'url': 'https://example.com/page',
            'content_type': 'text/html',
            'body': '<html>half a page',
            'truncated': true,
          }),
          200,
        ),
      });
      final tool = webFetchTool(env: env, config: hostConfig(client));
      await expectLater(
        tool.execute(
          {'url': 'https://example.com/page', 'full': true},
          null,
          null,
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('TRUNCATED'),
          ),
        ),
      );
      expect(
        (await env.exists('generated')).valueOrNull,
        anyOf(isFalse, isNull),
      );
    });

    test(
      'relay 200 without any body field stores nothing (no empty artifact)',
      () async {
        final env = _env();
        final client = _jsonClient({
          'relay.example/v1/web/fetch': (_) => http.Response(
            jsonEncode({'url': 'https://example.com/page'}),
            200,
          ),
        });
        final tool = webFetchTool(env: env, config: hostConfig(client));
        await expectLater(
          tool.execute(
            {'url': 'https://example.com/page', 'full': true},
            null,
            null,
          ),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              contains('no body'),
            ),
          ),
        );
        expect(
          (await env.exists('generated')).valueOrNull,
          anyOf(isFalse, isNull),
        );
      },
    );

    test(
      'relay 200 with INVALID body_base64 stores nothing (no empty artifact)',
      () async {
        final env = _env();
        final client = _jsonClient({
          'relay.example/v1/web/fetch': (_) => http.Response(
            jsonEncode({
              'url': 'https://example.com/page',
              'content_type': 'text/html',
              'body_base64': '!!!not-base64!!!',
            }),
            200,
          ),
        });
        final tool = webFetchTool(env: env, config: hostConfig(client));
        await expectLater(
          tool.execute(
            {'url': 'https://example.com/page', 'full': true},
            null,
            null,
          ),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              contains('EMPTY body'),
            ),
          ),
        );
        expect(
          (await env.exists('generated')).valueOrNull,
          anyOf(isFalse, isNull),
        );
      },
    );

    test(
      'relay 200 with an EMPTY body string stores nothing (no empty artifact)',
      () async {
        final env = _env();
        final client = _jsonClient({
          'relay.example/v1/web/fetch': (_) => http.Response(
            jsonEncode({
              'url': 'https://example.com/page',
              'content_type': 'text/html',
              'body': '',
            }),
            200,
          ),
        });
        final tool = webFetchTool(env: env, config: hostConfig(client));
        await expectLater(
          tool.execute(
            {'url': 'https://example.com/page', 'full': true},
            null,
            null,
          ),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              contains('EMPTY body'),
            ),
          ),
        );
        expect(
          (await env.exists('generated')).valueOrNull,
          anyOf(isFalse, isNull),
        );
      },
    );

    test(
      'harness-side cap on the relay body: error names both sizes',
      () async {
        final env = _env();
        final body = _longPage(fillerBytes: 5000);
        final client = _jsonClient({
          'relay.example/v1/web/fetch': (_) => http.Response(
            jsonEncode({
              'url': 'https://example.com/big',
              'content_type': 'text/html',
              'body': body,
              'truncated': false,
            }),
            200,
          ),
        });
        final tool = webFetchTool(
          env: env,
          config: hostConfig(client, maxFullCaptureBytes: 2048),
        );
        await expectLater(
          tool.execute(
            {'url': 'https://example.com/big', 'full': true},
            null,
            null,
          ),
          throwsA(
            isA<WebFullCaptureTooLarge>().having(
              (e) => e.toString(),
              'text',
              allOf(contains('2048'), contains('${utf8.encode(body).length}')),
            ),
          ),
        );
        expect(
          (await env.exists('generated')).valueOrNull,
          anyOf(isFalse, isNull),
        );
      },
    );

    test(
      'E1 via relay: 502 keeps the host error contract, stores nothing',
      () async {
        final env = _env();
        final client = _jsonClient({
          'relay.example/v1/web/fetch': (_) => http.Response(
            jsonEncode({
              'error': {
                'type': 'upstream_failure',
                'message': 'rebox backend exploded',
              },
            }),
            502,
          ),
        });
        final tool = webFetchTool(env: env, config: hostConfig(client));
        await expectLater(
          tool.execute(
            {'url': 'https://example.com/failing', 'full': true},
            null,
            null,
          ),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              allOf(contains('502'), contains('upstream_failure')),
            ),
          ),
        );
        expect(
          (await env.exists('generated')).valueOrNull,
          anyOf(isFalse, isNull),
        );
      },
    );

    test(
      'AC5 via relay: zip mode packages page.html + assets + manifest',
      () async {
        final env = _env();
        final body = _longPage(fillerBytes: 100);
        final client = _jsonClient({
          'relay.example/v1/web/fetch': (_) => http.Response(
            jsonEncode({
              'url': 'https://example.com/catalog',
              'content_type': 'text/html',
              'body': body,
              'truncated': false,
              'assets': [
                {
                  'url': 'https://example.com/style.css',
                  'content_type': 'text/css',
                  'body_base64': base64Encode(utf8.encode('body{}')),
                },
                {
                  'url': 'https://example.com/logo.png',
                  'content_type': 'image/png',
                  'body_base64': base64Encode(List.filled(700 * 1024, 9)),
                },
              ],
            }),
            200,
          ),
        });
        final tool = webFetchTool(env: env, config: hostConfig(client));
        final result = await tool.execute(
          {'url': 'https://example.com/catalog', 'full': 'zip'},
          null,
          null,
        );
        final text = _textOf(result);
        expect(text, matches(RegExp(r'generated/web_fetch/\S+\.zip')));
        final listing = await env.listDir('generated/web_fetch');
        final zipPath =
            'generated/web_fetch/${listing.valueOrNull!.single.name}';
        final bytes = (await env.readBinaryFile(zipPath)).valueOrNull!;
        final decoded = ZipDecoder().decodeBytes(bytes);
        final names = decoded.files.map((f) => f.name).toSet();
        expect(names, contains('page.html'));
        expect(names, contains('index.json'));
        expect(names, contains('assets/style.css'));
        expect(names, isNot(contains('assets/logo.png')));
        final manifest =
            jsonDecode(
                  utf8.decode(
                    decoded.files
                            .firstWhere((f) => f.name == 'index.json')
                            .content
                        as List<int>,
                  ),
                )
                as Map<String, dynamic>;
        expect((manifest['dropped_assets'] as List), hasLength(1));
      },
    );

    test('relay-packaged zip_base64 is stored directly', () async {
      final env = _env();
      final archive = Archive()
        ..addFile(ArchiveFile.string('page.html', '<html></html>'));
      final zipBytes = ZipEncoder().encode(archive);
      final client = _jsonClient({
        'relay.example/v1/web/fetch': (_) => http.Response(
          jsonEncode({
            'url': 'https://example.com/page',
            'zip_base64': base64Encode(zipBytes),
          }),
          200,
        ),
      });
      final tool = webFetchTool(env: env, config: hostConfig(client));
      final result = await tool.execute(
        {'url': 'https://example.com/page', 'full': 'zip'},
        null,
        null,
      );
      final text = _textOf(result);
      expect(text, matches(RegExp(r'generated/web_fetch/\S+\.zip')));
      final listing = await env.listDir('generated/web_fetch');
      final bytes = (await env.readBinaryFile(
        'generated/web_fetch/${listing.valueOrNull!.single.name}',
      )).valueOrNull!;
      expect(bytes, zipBytes);
    });
  });

  group('IT: gate interplay', () {
    test('denied URL: gate note fires before any capture', () async {
      final client = _streamClient((request, _) async {
        fail('the gated client must not be reached');
      });
      final tool = webFetchTool(
        env: _env(),
        config: WebSearchConfig(
          httpClient: client,
          networkGate: CubeNetworkGate(
            () => CubeSpec(
              name: 'l1-core',
              tools: const CubeToolPolicy(allow: {'git'}),
              network: const CubeNetworkPolicy(allow: []),
            ),
          ),
        ),
      );
      final result = await tool.execute(
        {'url': 'https://example.com/page', 'full': true},
        null,
        null,
      );
      expect(_textOf(result), contains('fa_cube['));
    });
  });
}

/// Env whose storage is exhausted (E4).
class _FullEnv extends ForwardingFs {
  _FullEnv() : super(MemoryExecutionEnv(cwd: '/session-sandbox'));

  @override
  Future<Result<void, FileError>> writeBinaryFile(
    String path,
    Uint8List content,
  ) async {
    return Err(FileError(FileErrorCode.unknown, 'no space left on device'));
  }
}
