library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart' as http_testing;
import 'package:test/test.dart';

const _endpoint = 'https://api.aiin.by/v1/web/fetch';
const _target = 'https://example.com/page';

Map<String, Object?> _success({
  int status = 200,
  String body = 'hello',
  String? finalUrl,
  int redirects = 0,
  String contentType = 'text/plain',
  Map<String, String>? headers,
  bool truncated = false,
  int? bodyBytes,
}) => {
  'v': 1,
  'status': status,
  'final_url': finalUrl ?? _target,
  'redirects': redirects,
  'content_type': contentType,
  'headers': headers ?? {'content-type': contentType},
  'body': body,
  'truncated': truncated,
  'body_bytes': bodyBytes ?? utf8.encode(body).length,
};

HostShellHttpRequest _request({
  Duration timeout = const Duration(milliseconds: 400),
  Map<String, String> headers = const {'User-Agent': 'Fa test'},
  int maxBytes = 1024,
}) => HostShellHttpRequest(
  url: Uri.parse(_target),
  headers: headers,
  timeout: timeout,
  maxBytes: maxBytes,
);

void main() {
  group('HostWebToolErrorDecoder', () {
    test('decodes the exact AIN 429 without retaining the raw body', () {
      const serverMessage =
          'rate limit exceeded for this credential; retry after retry_after_s seconds';
      final response = http.Response(
        jsonEncode({
          'error': {
            'type': 'rate_limited',
            'message': serverMessage,
            'retry_after_s': 10,
          },
        }),
        429,
        headers: {'retry-after': '60'},
      );
      final error = const HostWebToolErrorDecoder().decode(
        operation: 'web_fetch',
        response: response,
      );
      expect(error.operation, 'web_fetch');
      expect(error.statusCode, 429);
      expect(error.errorType, 'rate_limited');
      expect(error.serverMessage, serverMessage);
      expect(error.retryAfter, const Duration(seconds: 60));
      expect(error.retryAfterCapped, isFalse);
      expect(error.message, isNot(contains('retry_after_s":10')));
    });

    test('valid header wins; invalid header falls back to nested seconds', () {
      final decoder = const HostWebToolErrorDecoder();
      http.Response response(String header, Object? nested) => http.Response(
        jsonEncode({
          'error': {'type': 'rate_limited', 'retry_after_s': nested},
        }),
        429,
        headers: {'retry-after': header},
      );
      expect(
        decoder
            .decode(operation: 'web_search', response: response('7', 60))
            .retryAfter,
        const Duration(seconds: 7),
      );
      expect(
        decoder
            .decode(
              operation: 'web_search',
              response: response('not-a-delay', 12),
            )
            .retryAfter,
        const Duration(seconds: 12),
      );
      for (final invalid in <Object>['12', 1.5, true]) {
        expect(
          decoder
              .decode(
                operation: 'web_search',
                response: response('invalid', invalid),
              )
              .retryAfter,
          isNull,
        );
      }
    });

    test('HTTP dates use the injected clock and past dates become zero', () {
      final decoder = HostWebToolErrorDecoder(
        clock: () => DateTime.utc(2015, 10, 21, 7, 27, 0),
      );
      HostWebToolError decode(String date) => decoder.decode(
        operation: 'web_fetch',
        response: http.Response('{}', 429, headers: {'retry-after': date}),
      );
      expect(
        decode('Wed, 21 Oct 2015 07:28:00 GMT').retryAfter,
        const Duration(seconds: 60),
      );
      expect(decode('Wed, 21 Oct 2015 07:26:00 GMT').retryAfter, Duration.zero);
    });

    test('caps positive delays at 24 hours and retains the cap marker', () {
      final error = const HostWebToolErrorDecoder().decode(
        operation: 'web_fetch',
        response: http.Response('{}', 429, headers: {'retry-after': '90000'}),
      );
      expect(error.retryAfter, const Duration(hours: 24));
      expect(error.retryAfterCapped, isTrue);
      expect(renderHostWebToolError(error), contains('at least 24 hours'));
      expect(renderHostWebToolError(error), contains('capped'));
    });

    test('huge decimal Retry-After values cap before Duration overflow', () {
      const boundaries = [
        '9223372036854775808',
        '9223372036854',
        '9223372036855',
        '999999999999999999999999999999999999999999',
      ];
      for (final value in boundaries) {
        final headerError = const HostWebToolErrorDecoder().decode(
          operation: 'web_fetch',
          response: http.Response(
            '{"error":{"type":"rate_limited","retry_after_s":7}}',
            429,
            headers: {'retry-after': value},
          ),
        );
        expect(headerError.retryAfter, const Duration(hours: 24));
        expect(headerError.retryAfterCapped, isTrue);

        final nestedError = const HostWebToolErrorDecoder().decode(
          operation: 'web_fetch',
          response: http.Response(
            '{"error":{"type":"rate_limited","retry_after_s":$value}}',
            429,
          ),
        );
        expect(nestedError.retryAfter, const Duration(hours: 24));
        expect(nestedError.retryAfterCapped, isTrue);
      }
    });

    test(
      'hex and normalized invalid HTTP dates fall back to nested seconds',
      () {
        for (final header in ['0x3c', 'Tue, 31 Feb 2015 07:28:00 GMT']) {
          final error = const HostWebToolErrorDecoder().decode(
            operation: 'web_fetch',
            response: http.Response(
              '{"error":{"type":"rate_limited","retry_after_s":7}}',
              429,
              headers: {'retry-after': header},
            ),
          );
          expect(error.retryAfter, const Duration(seconds: 7));
          expect(error.retryAfterCapped, isFalse);
        }
      },
    );

    test(
      'nested retry ignores unrelated later fields and matching strings',
      () {
        final bodies = [
          '{"error":{"type":"rate_limited","retry_after_s":60},'
              '"retry_after_s":0}',
          jsonEncode({
            'error': {'type': 'rate_limited', 'retry_after_s': 60},
            'note': '"retry_after_s":0',
          }),
        ];
        for (final body in bodies) {
          final error = const HostWebToolErrorDecoder().decode(
            operation: 'web_fetch',
            response: http.Response(body, 429),
          );
          expect(error.retryAfter, const Duration(seconds: 60));
        }
      },
    );

    test('fractional HTTP-date cooldowns render ceiling seconds', () {
      HostWebToolError decode(DateTime now) =>
          HostWebToolErrorDecoder(clock: () => now).decode(
            operation: 'web_fetch',
            response: http.Response(
              '{}',
              429,
              headers: {'retry-after': 'Wed, 21 Oct 2015 07:28:00 GMT'},
            ),
          );
      final halfSecond = decode(DateTime.utc(2015, 10, 21, 7, 27, 59, 500));
      expect(halfSecond.retryAfter, const Duration(milliseconds: 500));
      expect(
        renderHostWebToolError(halfSecond),
        contains('retry after 1 second;'),
      );
      expect(
        renderHostWebToolError(halfSecond),
        isNot(contains('retry after 0')),
      );

      final sixtyPointFive = decode(DateTime.utc(2015, 10, 21, 7, 26, 59, 500));
      expect(sixtyPointFive.retryAfter, const Duration(milliseconds: 60500));
      expect(
        renderHostWebToolError(sixtyPointFive),
        contains('retry after 61 seconds;'),
      );
    });

    test('safe fields are bounded, control-stripped, and secret-free', () {
      const secret = 'bridged-canary-secret';
      final error = const HostWebToolErrorDecoder().decode(
        operation: 'web_fetch',
        response: http.Response(
          jsonEncode({
            'error': {
              'type': 'rate_limited\u0000${'t' * 100}',
              'message': 'bad\nBearer $secret ${'m' * 250}',
              'retry_after_s': 0,
              'authorization': secret,
            },
            'raw': secret,
          }),
          429,
        ),
      );
      expect(error.errorType!.length, lessThanOrEqualTo(64));
      expect(error.serverMessage!.length, lessThanOrEqualTo(200));
      expect(error.serverMessage, isNot(contains('\n')));
      expect(error.message, isNot(contains(secret)));
      expect(error.toString(), isNot(contains(secret)));
      expect(error.retryAfter, Duration.zero);
      expect(renderHostWebToolError(error), isNot(contains('retry after')));
    });

    test('redacts an 80-character secret from error.type before bounding', () {
      final canary = 's' * 80;
      final leakedPrefix = canary.substring(0, 64);
      final error = HostWebToolErrorDecoder(sensitiveValues: [canary]).decode(
        operation: 'web_fetch',
        response: http.Response(
          jsonEncode({
            'error': {'type': canary, 'message': 'slow down'},
          }),
          429,
        ),
      );
      for (final output in <String>[
        error.errorType ?? '',
        error.message,
        error.toString(),
        renderHostWebToolError(error),
      ]) {
        expect(output, isNot(contains(canary)));
        expect(output, isNot(contains(leakedPrefix)));
      }
    });

    test('malformed and untyped objects degrade to status-only errors', () {
      for (final body in <String>[
        'not json',
        '[]',
        '{"error":{"message":"untyped raw secret"}}',
        '{"error":42}',
      ]) {
        final error = const HostWebToolErrorDecoder().decode(
          operation: 'web_search',
          response: http.Response(body, 502),
        );
        expect(error.statusCode, 502);
        expect(error.errorType, isNull);
        expect(error.serverMessage, isNull);
        expect(error.message, isNot(contains('untyped raw secret')));
        expect(error.message, isNot(contains('not json')));
      }
    });
  });

  group('HostToolResultRenderer', () {
    test('renders direct, same-operation, and shell-prefixed failures', () {
      const renderer = HostToolResultRenderer();
      final error = HostWebToolError(
        operation: 'web_shell',
        statusCode: 429,
        errorType: 'rate_limited',
        serverMessage: 'slow down',
        retryAfter: const Duration(seconds: 4),
      );
      expect(error.safeMessage, error.serverMessage);
      expect(renderer.render(error), renderHostWebToolError(error));
      expect(
        renderer.render(error, operation: 'web_shell'),
        renderHostWebToolError(error),
      );
      final curl = renderer.render(error, operation: 'curl');
      expect(curl, startsWith('curl: host rate limit (HTTP 429)'));
      expect(curl, contains('slow down'));
      expect(curl, contains('retry after 4 seconds'));
      expect(curl, isNot(contains('web_shell')));

      final wget = renderer.render(
        HostWebToolError(
          operation: 'web_shell',
          statusCode: 502,
          errorType: 'protocol_error',
          serverMessage: 'bad relay',
          retryAfter: const Duration(seconds: 4),
        ),
        operation: 'wget',
      );
      expect(
        wget,
        'wget: host request failed (HTTP 502): protocol_error: bad relay.',
      );
      expect(wget, isNot(contains('retry after')));
    });
  });

  group('executeHostShellHttpV1', () {
    test('posts the exact dual-versioned request and decodes UTF-8', () async {
      final log = <http.Request>[];
      var token = 'first-token';
      final client = http_testing.MockClient((request) async {
        log.add(request);
        expect(request.url.toString(), _endpoint);
        expect(request.method, 'POST');
        // Live AIN production fixture: one I after A in X-AIN-Host-Http.
        expect(request.headers['X-AIN-Host-Http'], '1');
        expect(request.headers['content-type'], 'application/json');
        expect(request.headers['authorization'], 'Bearer second-token');
        expect(
          request.body,
          '{"v":1,"url":"$_target","method":"GET",'
          '"headers":{"User-Agent":"Fa test","Accept":"text/plain"},'
          '"follow_redirects":false,"timeout_ms":400,"max_bytes":1024}',
        );
        return http.Response.bytes(
          utf8.encode(jsonEncode(_success(body: 'hello ☃'))),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      });
      token = 'second-token';
      final response = await executeHostShellHttpV1(
        WebSearchConfig(
          httpClient: client,
          hostFetchUrl: Uri.parse(_endpoint),
          hostBearerToken: () => token,
        ),
        HostShellHttpRequest(
          url: Uri.parse(_target),
          headers: const {'user-agent': 'Fa test', 'ACCEPT': 'text/plain'},
          timeout: const Duration(milliseconds: 400),
          maxBytes: 1024,
        ),
      );
      expect(log, hasLength(1));
      expect(response.status, 200);
      expect(response.finalUrl, Uri.parse(_target));
      expect(response.redirects, 0);
      expect(response.contentType, 'text/plain');
      expect(response.body, 'hello ☃');
      expect(response.bodyBytes, utf8.encode('hello ☃').length);
      expect(response.truncated, isFalse);
      expect(response.headers['content-type'], 'text/plain');
    });

    test('origin 404 and 3xx are successful gateway responses', () async {
      final statuses = <int>[404, 302];
      final client = http_testing.MockClient((request) async {
        final status = statuses.removeAt(0);
        return http.Response(
          jsonEncode(
            _success(
              status: status,
              headers: {
                'content-type': 'text/plain',
                if (status == 302) 'location': '/next',
              },
            ),
          ),
          200,
        );
      });
      final config = WebSearchConfig(
        httpClient: client,
        hostFetchUrl: Uri.parse(_endpoint),
      );
      expect((await executeHostShellHttpV1(config, _request())).status, 404);
      final redirect = await executeHostShellHttpV1(config, _request());
      expect(redirect.status, 302);
      expect(redirect.headers['location'], '/next');
    });

    test(
      'accepts live AIN headerless empty and synthesized text responses',
      () async {
        // AIN-derived fixtures: empty 302/204 have content_type:'' and no
        // headers.content-type; a headerless nonempty body is text/plain.
        final fixtures = [
          _success(
            status: 302,
            body: '',
            contentType: '',
            headers: {'location': '/next'},
          ),
          _success(status: 204, body: '', contentType: '', headers: {}),
          _success(
            body: 'synthesized plain text',
            contentType: 'text/plain',
            headers: {},
          ),
        ];
        var calls = 0;
        final config = WebSearchConfig(
          httpClient: http_testing.MockClient((request) async {
            return http.Response(jsonEncode(fixtures[calls++]), 200);
          }),
          hostFetchUrl: Uri.parse(_endpoint),
        );
        final emptyRedirect = await executeHostShellHttpV1(config, _request());
        expect(emptyRedirect.status, 302);
        expect(emptyRedirect.contentType, '');
        expect(emptyRedirect.body, isEmpty);
        expect(emptyRedirect.headers['location'], '/next');
        expect(emptyRedirect.headers.containsKey('content-type'), isFalse);

        final empty204 = await executeHostShellHttpV1(config, _request());
        expect(empty204.status, 204);
        expect(empty204.contentType, '');
        expect(empty204.bodyBytes, 0);

        final plain = await executeHostShellHttpV1(config, _request());
        expect(plain.contentType, 'text/plain');
        expect(plain.body, 'synthesized plain text');
        expect(plain.headers.containsKey('content-type'), isFalse);
      },
    );

    test('accepts AIN-valid YAML and V1 JavaScript MIMEs', () async {
      const contentTypes = [
        'text/javascript',
        'application/javascript',
        'application/x-javascript',
        'application/yaml',
      ];
      var calls = 0;
      final config = WebSearchConfig(
        httpClient: http_testing.MockClient((request) async {
          final contentType = contentTypes[calls++];
          return http.Response(
            jsonEncode(
              _success(body: 'const x = 1;', contentType: contentType),
            ),
            200,
          );
        }),
        hostFetchUrl: Uri.parse(_endpoint),
      );
      for (final contentType in contentTypes) {
        final response = await executeHostShellHttpV1(config, _request());
        expect(response.contentType, contentType);
        expect(response.body, 'const x = 1;');
      }
    });

    test('maps every exact AIN typed failure without a legacy retry', () async {
      final fixtures = <(int, String)>[
        (400, 'protocol_error'),
        (502, 'protocol_error'),
        (400, 'invalid_url'),
        (400, 'ssrf'),
        (504, 'timeout'),
        (413, 'too_large'),
        (415, 'blocked_content_type'),
        (429, 'rate_limited'),
      ];
      var calls = 0;
      final client = http_testing.MockClient((request) async {
        calls++;
        final fixture = fixtures[calls - 1];
        expect(request.headers.containsKey('X-AIN-Host-Http'), isTrue);
        expect(jsonDecode(request.body)['v'], 1);
        return http.Response(
          jsonEncode({
            'error': {
              'type': fixture.$2,
              'message': 'safe ${fixture.$2}',
              if (fixture.$1 == 429) 'retry_after_s': 3,
            },
          }),
          fixture.$1,
          headers: {if (fixture.$1 == 429) 'retry-after': '4'},
        );
      });
      final config = WebSearchConfig(
        httpClient: client,
        hostFetchUrl: Uri.parse(_endpoint),
      );
      for (final fixture in fixtures) {
        await expectLater(
          executeHostShellHttpV1(config, _request()),
          throwsA(
            isA<HostWebToolError>()
                .having((e) => e.operation, 'operation', 'web_shell')
                .having((e) => e.statusCode, 'status', fixture.$1)
                .having((e) => e.errorType, 'type', fixture.$2)
                .having(
                  (e) => e.retryAfter,
                  'retryAfter',
                  fixture.$1 == 429 ? const Duration(seconds: 4) : isNull,
                ),
          ),
        );
      }
      expect(calls, fixtures.length);
    });

    test('rejects malformed success envelopes as protocol errors', () async {
      final invalidBodies = <Map<String, Object?>>[
        {..._success(), 'v': 0},
        {..._success(), 'status': '200'},
        {..._success(), 'final_url': 'https://other.example/final'},
        {..._success(), 'redirects': 1},
        {..._success(), 'body': 42},
        {..._success(), 'truncated': true},
        {..._success(), 'body_bytes': 99},
        {..._success(), 'content_type': 'image/png'},
        _success(body: 'missing MIME', contentType: '', headers: {}),
        {
          ..._success(),
          'headers': {'content-type': 42},
        },
        {
          ..._success(),
          'headers': {'content-type': 'text/plain', 'x': 'y'},
        },
        {
          ..._success(),
          'headers': {
            'content-type': 'text/plain',
            'last-modified': 'x' * 2049,
          },
        },
      ];
      var calls = 0;
      final client = http_testing.MockClient((request) async {
        return http.Response(jsonEncode(invalidBodies[calls++]), 200);
      });
      final config = WebSearchConfig(
        httpClient: client,
        hostFetchUrl: Uri.parse(_endpoint),
      );
      for (var i = 0; i < invalidBodies.length; i++) {
        await expectLater(
          executeHostShellHttpV1(config, _request()),
          throwsA(
            isA<HostWebToolError>()
                .having((e) => e.statusCode, 'status', 502)
                .having((e) => e.errorType, 'type', 'protocol_error'),
          ),
          reason: 'invalid fixture $i',
        );
      }
      expect(calls, invalidBodies.length);
    });

    test(
      'validates leading, trailing, paired, and non-BMP surrogates',
      () async {
        Future<HostShellHttpResponse> decode(String body) {
          return executeHostShellHttpV1(
            WebSearchConfig(
              httpClient: http_testing.MockClient((request) async {
                return http.Response.bytes(
                  utf8.encode(jsonEncode(_success(body: body))),
                  200,
                  headers: {'content-type': 'application/json; charset=utf-8'},
                );
              }),
              hostFetchUrl: Uri.parse(_endpoint),
            ),
            _request(),
          );
        }

        for (final valid in ['plain', '😀', '😀🚀']) {
          expect((await decode(valid)).body, valid);
        }
        final invalid = [
          String.fromCharCodes([0xdc00, 0x61]),
          String.fromCharCodes([0x61, 0xd800]),
          String.fromCharCodes([0xd800, 0x41]),
          String.fromCharCodes([0xd800, 0xd800, 0xdc00]),
          String.fromCharCodes([0xd83d, 0xde00, 0xdc00]),
        ];
        for (final body in invalid) {
          await expectLater(
            decode(body),
            throwsA(
              isA<HostWebToolError>()
                  .having((e) => e.statusCode, 'status', 502)
                  .having((e) => e.errorType, 'type', 'protocol_error'),
            ),
          );
        }
      },
    );

    test('rejects over-cap and mismatched UTF-8 byte counts', () async {
      final client = http_testing.MockClient((request) async {
        return http.Response(
          jsonEncode(_success(body: 'ab', bodyBytes: 2)),
          200,
        );
      });
      await expectLater(
        executeHostShellHttpV1(
          WebSearchConfig(
            httpClient: client,
            hostFetchUrl: Uri.parse(_endpoint),
          ),
          _request(maxBytes: 1),
        ),
        throwsA(isA<HostWebToolError>()),
      );
    });

    test(
      'invalid redirect locations fail closed without echoing them',
      () async {
        for (final location in <String>[
          'a' * 2049,
          '/next\nsecret-canary',
          String.fromCharCodes([0x2f, 0xd800]),
        ]) {
          final client = http_testing.MockClient((request) async {
            return http.Response(
              jsonEncode(
                _success(
                  status: 302,
                  headers: {'content-type': 'text/plain', 'location': location},
                ),
              ),
              200,
            );
          });
          await expectLater(
            executeHostShellHttpV1(
              WebSearchConfig(
                httpClient: client,
                hostFetchUrl: Uri.parse(_endpoint),
              ),
              _request(),
            ),
            throwsA(
              isA<HostWebToolError>()
                  .having((e) => e.statusCode, 'status', 502)
                  .having((e) => e.errorType, 'type', 'protocol_error')
                  .having(
                    (e) => e.serverMessage,
                    'message',
                    'invalid redirect location',
                  )
                  .having(
                    (e) => e.message,
                    'safe output',
                    isNot(contains('secret-canary')),
                  ),
            ),
          );
        }
      },
    );

    test(
      'rejects bad request headers, URL, timeout, and cap before HTTP',
      () async {
        var calls = 0;
        final config = WebSearchConfig(
          httpClient: http_testing.MockClient((request) async {
            calls++;
            return http.Response('', 500);
          }),
          hostFetchUrl: Uri.parse(_endpoint),
        );
        final requests = <HostShellHttpRequest>[
          HostShellHttpRequest(
            url: Uri.parse('file:///tmp/x'),
            headers: const {},
            timeout: const Duration(seconds: 1),
            maxBytes: 10,
          ),
          _request(headers: const {'Referer': 'https://example.com'}),
          _request(headers: const {'Accept': 'a\nb'}),
          _request(headers: const {'Accept': 'a', 'accept': 'b'}),
          _request(timeout: Duration.zero),
          _request(timeout: const Duration(seconds: 121)),
          _request(maxBytes: 0),
          _request(maxBytes: 1024 * 1024 + 1),
        ];
        for (final request in requests) {
          await expectLater(
            executeHostShellHttpV1(config, request),
            throwsA(isA<HostWebToolError>()),
          );
        }
        expect(calls, 0);
      },
    );

    test(
      'covers endpoint, policy, cancellation, and transport failures',
      () async {
        var calls = 0;
        final client = http_testing.MockClient((request) async {
          calls++;
          throw http.ClientException('Bearer transport-canary');
        });
        await expectLater(
          executeHostShellHttpV1(
            WebSearchConfig(httpClient: client),
            _request(),
          ),
          throwsA(isA<HostWebToolError>()),
        );
        expect(calls, 0);

        await expectLater(
          executeHostShellHttpV1(
            WebSearchConfig(
              httpClient: client,
              hostFetchUrl: Uri.parse(_endpoint),
              networkGate: CubeNetworkGate(
                () => CubeSpec(
                  name: 'deny-all',
                  tools: const CubeToolPolicy(allow: {'git'}),
                  network: const CubeNetworkPolicy(allow: []),
                ),
              ),
            ),
            _request(),
          ),
          throwsA(
            isA<HostWebToolError>()
                .having((e) => e.statusCode, 'status', 400)
                .having((e) => e.errorType, 'type', 'ssrf'),
          ),
        );
        expect(calls, 0);

        final cancelled = CancelTokenSource()..cancel('stop');
        await expectLater(
          executeHostShellHttpV1(
            WebSearchConfig(
              httpClient: client,
              hostFetchUrl: Uri.parse(_endpoint),
            ),
            _request(),
            cancelToken: cancelled.token,
          ),
          throwsA(isA<CancelledException>()),
        );
        expect(calls, 0);

        await expectLater(
          executeHostShellHttpV1(
            WebSearchConfig(
              httpClient: client,
              hostFetchUrl: Uri.parse(_endpoint),
            ),
            _request(),
          ),
          throwsA(
            isA<HostWebToolError>()
                .having((e) => e.statusCode, 'status', 502)
                .having((e) => e.errorType, 'type', 'protocol_error')
                .having(
                  (e) => e.message,
                  'safe message',
                  isNot(contains('transport-canary')),
                ),
          ),
        );
        expect(calls, 1);
      },
    );

    test('uses the requested timeout and reports typed 504', () async {
      final config = WebSearchConfig(
        httpClient: http_testing.MockClient((request) async {
          await Future<void>.delayed(const Duration(milliseconds: 80));
          return http.Response(jsonEncode(_success()), 200);
        }),
        hostFetchUrl: Uri.parse(_endpoint),
      );
      await expectLater(
        executeHostShellHttpV1(
          config,
          _request(timeout: const Duration(milliseconds: 10)),
        ),
        throwsA(
          isA<HostWebToolError>()
              .having((e) => e.statusCode, 'status', 504)
              .having((e) => e.errorType, 'type', 'timeout'),
        ),
      );
    });

    test(
      'cooperative cancellation returns promptly and decodes no result',
      () async {
        final responseReady = Completer<http.Response>();
        final source = CancelTokenSource();
        final future = executeHostShellHttpV1(
          WebSearchConfig(
            httpClient: http_testing.MockClient(
              (request) => responseReady.future,
            ),
            hostFetchUrl: Uri.parse(_endpoint),
          ),
          _request(timeout: const Duration(seconds: 2)),
          cancelToken: source.token,
        );
        source.cancel('stop');
        await expectLater(future, throwsA(isA<CancelledException>()));
        responseReady.complete(http.Response(jsonEncode(_success()), 200));
      },
    );
  });
}
