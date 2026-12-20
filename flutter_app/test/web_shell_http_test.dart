import 'dart:async';
import 'dart:convert';

import 'package:fa/sandbox/host_web_shell_http.dart';
import 'package:fa/sandbox/memory_shell.dart';
import 'package:fa/sandbox/web_shell_http.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  group('ParsedWebShellGet', () {
    test('curl parses the bounded GET surface and last-wins headers', () {
      final plan = ParsedWebShellGet.curl([
        '-s',
        '-L',
        '-A',
        'first',
        '-H',
        'accept: text/html',
        '--header',
        'User-Agent: second',
        '-A',
        'final-agent',
        '-H',
        'ACCEPT-LANGUAGE: be-BY',
        '--max-time',
        '40',
        '-w',
        r'code=%{http_code}\n',
        '-o',
        'out/page.html',
        '-f',
        'https://example.com/start',
      ], cwd: '/tmp');

      expect(plan.program, 'curl');
      expect(plan.url, Uri.parse('https://example.com/start'));
      expect(plan.headers, {
        'Accept': 'text/html',
        'User-Agent': 'final-agent',
        'Accept-Language': 'be-BY',
      });
      expect(plan.timeout, const Duration(seconds: 40));
      expect(plan.outputFile, 'out/page.html');
      expect(plan.followRedirects, isTrue);
      expect(plan.silent, isTrue);
      expect(plan.fail, isTrue);
    });

    test(
      'curl accepts combined boolean short flags from real shell commands',
      () {
        final plan = ParsedWebShellGet.curl([
          '-sS',
          '-o',
          '/tmp/tool_probe.html',
          'https://example.com/',
        ], cwd: '/');
        expect(plan.silent, isTrue);
        expect(plan.outputFile, '/tmp/tool_probe.html');
        expect(plan.url, Uri.parse('https://example.com/'));

        final redirecting = ParsedWebShellGet.curl([
          '-sSLf',
          'https://example.com/',
        ]);
        expect(redirecting.silent, isTrue);
        expect(redirecting.followRedirects, isTrue);
        expect(redirecting.fail, isTrue);
        expect(
          () => ParsedWebShellGet.curl(['-sX', 'https://example.com']),
          throwsA(isA<WebShellGetException>()),
        );
      },
    );

    test(
      'wget parses output, safe headers and timeout; redirects default on',
      () {
        final plan = ParsedWebShellGet.wget([
          '-q',
          '-O',
          '-',
          '--header=Accept: application/json',
          '--user-agent=wget-agent',
          '--timeout=0.25',
          'https://example.com/data',
        ]);

        expect(plan.program, 'wget');
        expect(plan.outputFile, '-');
        expect(plan.headers, {
          'Accept': 'application/json',
          'User-Agent': 'wget-agent',
        });
        expect(plan.timeout, const Duration(milliseconds: 250));
        expect(plan.followRedirects, isTrue);
        expect(plan.silent, isTrue);
      },
    );

    test('dangerous, ambiguous and malformed forms fail during parsing', () {
      final curlCases = <List<String>>[
        ['-d', 'x', 'https://example.com'],
        ['-X', 'GET', 'https://example.com'],
        ['--upload-file', '/tmp/x', 'https://example.com'],
        ['--cookie', 'x=y', 'https://example.com'],
        ['-H', 'Referer: https://elsewhere', 'https://example.com'],
        ['-H', 'Authorization: secret', 'https://example.com'],
        ['-H', 'Bad Header: x', 'https://example.com'],
        ['-H', 'Accept: a\u0000b', 'https://example.com'],
        ['-H', 'Accept: a\u0085b', 'https://example.com'],
        ['--max-time', '0', 'https://example.com'],
        ['--max-time', 'NaN', 'https://example.com'],
        ['--max-time', '121', 'https://example.com'],
        ['-w', '%{url_effective}', 'https://example.com'],
        ['https://example.com/a', 'https://example.com/b'],
        ['file:///tmp/a'],
        ['https://user:pass@example.com/a'],
        ['-o', '/tmp/bad\u0000name', 'https://example.com'],
        ['-o', '../../outside', 'https://example.com'],
        ['--url', 'https://example.com'],
      ];
      for (final args in curlCases) {
        expect(
          () => ParsedWebShellGet.curl(args, cwd: '/'),
          throwsA(isA<WebShellGetException>()),
          reason: args.join(' '),
        );
      }
      for (final args in <List<String>>[
        ['--post-data=x', 'https://example.com'],
        ['--recursive', 'https://example.com'],
        ['--no-check-certificate', 'https://example.com'],
        ['--header=Cookie: x=y', 'https://example.com'],
        ['--timeout=-1', 'https://example.com'],
      ]) {
        expect(
          () => ParsedWebShellGet.wget(args),
          throwsA(isA<WebShellGetException>()),
          reason: args.join(' '),
        );
      }
    });

    test('header controls are rejected before ordinary-space trimming', () {
      for (final raw in <String>[
        'Accept:\ttext/plain',
        'Accept: text/plain\r\nX-Test: bad',
        'Accept: text/plain\u007f',
        'Accept: text/plain\u0085',
        'User-Agent\t: agent',
        ' User-Agent: agent',
      ]) {
        expect(
          () => ParsedWebShellGet.curl(['-H', raw, 'https://example.com']),
          throwsA(isA<WebShellGetException>()),
          reason: raw,
        );
      }
      final plan = ParsedWebShellGet.curl([
        '-H',
        'Accept:  text/plain  ',
        'https://example.com',
      ]);
      expect(plan.headers['Accept'], 'text/plain');
    });

    test(
      'supported write-out escapes are validated without losing literals',
      () {
        final plan = ParsedWebShellGet.curl([
          '-w',
          r'literal=%% tab=\t line=\n code=%{http_code}',
          'https://example.com',
        ]);
        expect(
          renderWebShellWriteOut(plan.writeOut!, 201),
          'literal=% tab=\t line=\n code=201',
        );
        expect(
          renderWebShellWriteOut(plan.writeOut!, null),
          endsWith('code=000'),
        );
      },
    );
  });

  group('browser MemoryShell relay', () {
    test(
      'incident curl uses one relay, zero direct, virtual -o and wc',
      () async {
        final body = '<html>зимние шины</html>';
        final relay = FakeWebShellHttpRelay([
          shellResponse(body: body, contentType: 'text/html'),
        ]);
        final fixture = browserShell(relay);
        final result = await fixture.env.exec(
          'curl -s -L --max-time 40 -A "Mozilla/5.0 test" '
          '"https://tyreg.by/catalog/tires/zima-265-35-r22/" '
          '-o /tmp/tyreg265.html; echo "265: \$(wc -c < /tmp/tyreg265.html)"',
        );

        expect(result.isOk, isTrue, reason: result.errorOrNull.toString());
        final r = result.valueOrNull!;
        expect(r.exitCode, 0, reason: r.stderr);
        expect(r.stdout, '265: ${utf8.encode(body).length}\n');
        expect(r.stderr, isEmpty);
        expect(fixture.directCalls, 0);
        expect(relay.requests, hasLength(1));
        expect(
          relay.requests.single.url,
          Uri.parse('https://tyreg.by/catalog/tires/zima-265-35-r22/'),
        );
        expect(relay.requests.single.headers, {
          'User-Agent': 'Mozilla/5.0 test',
        });
        expect(relay.requests.single.timeout, const Duration(seconds: 40));
        expect(relay.requests.single.maxBytes, 1024 * 1024);
        expect(
          (await fixture.env.readTextFile('/tmp/tyreg265.html')).valueOrNull,
          body,
        );
      },
    );

    test(
      'wget twin writes through the virtual FS and defaults to redirects',
      () async {
        final relay = FakeWebShellHttpRelay([
          shellResponse(status: 302, headers: {'location': '/final'}),
          shellResponse(body: 'wheel-data'),
        ]);
        final fixture = browserShell(relay);
        final result = await fixture.env.exec(
          "wget -q --header='Accept: text/plain' --user-agent=wget-test "
          '--timeout=2 -O /tmp/wheel.txt https://example.com/start',
        );
        final r = result.valueOrNull!;
        expect(r.exitCode, 0, reason: r.stderr);
        expect(fixture.directCalls, 0);
        expect(relay.requests.map((r) => r.url.toString()), [
          'https://example.com/start',
          'https://example.com/final',
        ]);
        expect(
          relay.requests.every((r) => r.timeout == const Duration(seconds: 2)),
          isTrue,
        );
        expect(
          (await fixture.env.readTextFile('/tmp/wheel.txt')).valueOrNull,
          'wheel-data',
        );
      },
    );

    test('stdout, write-out, final origin status and -f exit semantics', () async {
      final relay = FakeWebShellHttpRelay([
        shellResponse(status: 404, body: 'missing'),
        shellResponse(status: 503, body: 'unavailable'),
        shellResponse(status: 302, headers: {'location': '/next'}),
        shellResponse(status: 201, body: 'created'),
      ]);
      final fixture = browserShell(relay);

      var r = (await fixture.env.exec(
        "curl -s -w 'status=%{http_code}' https://example.com/missing",
      )).valueOrNull!;
      expect(r.exitCode, 0);
      expect(r.stdout, 'missingstatus=404');

      r = (await fixture.env.exec(
        "curl -s -f -w '%{http_code}' -o /tmp/no-success.txt https://example.com/503",
      )).valueOrNull!;
      expect(r.exitCode, 22);
      expect(r.stdout, '503');
      expect(r.stderr, contains('curl:'));
      expect(
        (await fixture.env.readTextFile('/tmp/no-success.txt')).valueOrNull,
        isNull,
      );

      r = (await fixture.env.exec(
        "curl -s -L -w '%{http_code}' -o /tmp/final.txt https://example.com/start",
      )).valueOrNull!;
      expect(r.exitCode, 0, reason: r.stderr);
      expect(r.stdout, '201');
      expect(
        (await fixture.env.readTextFile('/tmp/final.txt')).valueOrNull,
        'created',
      );
      expect(fixture.directCalls, 0);
    });

    test(
      'unsupported forms fail before either transport and leave no file',
      () async {
        final relay = FakeWebShellHttpRelay([]);
        final fixture = browserShell(relay);
        final commands = [
          "curl -s -d 'x=y' https://example.com",
          "curl -s -H 'Referer: https://spy.example' https://example.com",
          "curl -s -H 'Accept:\ttext/plain' https://example.com",
          "curl -s -H 'User-Agent\u007f: agent' https://example.com",
          "curl -s --max-time 121 https://example.com",
          "curl -s -o /tmp/unsupported.txt --request GET https://example.com",
          "wget -q --post-data=x -O /tmp/unsupported.txt https://example.com",
          "wget -q --no-check-certificate https://example.com",
        ];
        for (final command in commands) {
          final r = (await fixture.env.exec(command)).valueOrNull!;
          expect(r.exitCode, isNonZero, reason: command);
          expect(r.stderr, isNotEmpty, reason: command);
        }
        expect(relay.requests, isEmpty);
        expect(fixture.directCalls, 0);
        expect(
          (await fixture.env.readTextFile('/tmp/unsupported.txt')).valueOrNull,
          isNull,
        );
      },
    );

    test(
      'browser without a host is explicit and makes no network call',
      () async {
        final fixture = browserShell(const UnavailableWebShellHttpRelay());
        for (final program in ['curl -s', 'wget -q']) {
          final r = (await fixture.env.exec(
            '$program https://example.com',
          )).valueOrNull!;
          expect(r.exitCode, isNonZero);
          expect(r.stderr, contains('tools.webFetch.url'));
          expect(r.stderr, isNot(contains('use web_fetch')));
        }
        expect(fixture.directCalls, 0);
      },
    );

    test('actionable host 429 is visible even in silent mode', () async {
      const rateLimited = WebShellHttpFailure(
        operation: 'web_shell',
        statusCode: 429,
        errorType: 'rate_limited',
        message: 'credential rate limit',
        retryAfter: Duration(seconds: 60),
      );
      final relay = FakeWebShellHttpRelay([rateLimited, rateLimited]);
      final fixture = browserShell(relay);
      for (final command in [
        'curl -s https://example.com',
        'wget -q https://example.com',
      ]) {
        final r = (await fixture.env.exec(command)).valueOrNull!;
        expect(r.exitCode, isNonZero);
        expect(r.stderr, contains('HTTP 429'));
        expect(r.stderr, contains('60 seconds'));
        expect(r.stderr, contains('do not retry'));
        expect(
          r.stderr,
          contains(command.startsWith('curl') ? 'curl:' : 'wget:'),
        );
      }
      expect(fixture.directCalls, 0);
    });

    test(
      'relay cap, truncation and byte-count failures create no success file',
      () async {
        final relay = FakeWebShellHttpRelay([
          shellResponse(body: 'xx', bodyBytes: 3),
          shellResponse(body: 'xx', truncated: true),
          shellResponse(body: 'x' * (1024 * 1024 + 1)),
        ]);
        final fixture = browserShell(relay);
        for (var i = 0; i < 3; i++) {
          final r = (await fixture.env.exec(
            'curl -s -o /tmp/invalid-body.txt https://example.com',
          )).valueOrNull!;
          expect(r.exitCode, isNonZero);
          expect(r.stderr, isNotEmpty);
        }
        expect(
          (await fixture.env.readTextFile('/tmp/invalid-body.txt')).valueOrNull,
          isNull,
        );
        expect(fixture.directCalls, 0);
      },
    );

    test('malformed single-hop relay responses never become success', () async {
      final relay = FakeWebShellHttpRelay([
        shellResponse(finalUrl: Uri.parse('https://other.example/final')),
        shellResponse(redirects: 1),
      ]);
      final fixture = browserShell(relay);
      for (var i = 0; i < 2; i++) {
        final r = (await fixture.env.exec(
          'curl -s -o /tmp/protocol.txt https://example.com/start',
        )).valueOrNull!;
        expect(r.exitCode, isNonZero);
        expect(r.stderr, contains('single-hop'));
      }
      expect(
        (await fixture.env.readTextFile('/tmp/protocol.txt')).valueOrNull,
        isNull,
      );
      expect(fixture.directCalls, 0);
    });

    test('exactly one MiB of UTF-8 text is accepted', () async {
      final body = 'x' * (1024 * 1024);
      final relay = FakeWebShellHttpRelay([shellResponse(body: body)]);
      final fixture = browserShell(relay);
      final r = (await fixture.env.exec(
        'curl -s -o /tmp/exact-cap.txt https://example.com',
      )).valueOrNull!;
      expect(r.exitCode, 0, reason: r.stderr);
      expect(
        (await fixture.env.readBinaryFile(
          '/tmp/exact-cap.txt',
        )).valueOrNull!.length,
        1024 * 1024,
      );
    });

    test(
      'timeout and cancellation are bounded and never fall back direct',
      () async {
        final pending = Completer<WebShellHttpResponse>();
        final relay = PendingWebShellHttpRelay(pending.future);
        final fixture = browserShell(relay);
        final r = (await fixture.env.exec(
          'curl -s --max-time 0.01 https://example.com',
        )).valueOrNull!;
        expect(r.exitCode, 28);
        expect(r.stderr, contains('timed out'));
        expect(fixture.directCalls, 0);

        final source = CancelTokenSource();
        final future = fixture.env.exec(
          'wget -q https://example.com',
          options: ShellExecOptions(cancelToken: source.token),
        );
        await relay.started.future;
        source.cancel('test-cancel');
        final cancelled = await future;
        if (cancelled.isOk) {
          expect(cancelled.valueOrNull!.exitCode, isNonZero);
          expect(cancelled.valueOrNull!.stderr, contains('cancel'));
        } else {
          expect(cancelled.errorOrNull!.code, ExecutionErrorCode.aborted);
        }
        expect(fixture.directCalls, 0);
        pending.complete(shellResponse(body: 'late'));
      },
    );

    test('deadline cancels the plan before late hops or file writes', () async {
      final redirect = Completer<WebShellHttpResponse>();
      final redirectRelay = PendingWebShellHttpRelay(redirect.future);
      final redirectFixture = browserShell(redirectRelay);
      final timedOut = (await redirectFixture.env.exec(
        'curl -s -L --max-time 0.01 -o /tmp/late-redirect.txt https://example.com/start',
      )).valueOrNull!;
      expect(timedOut.exitCode, 28);
      expect(redirectRelay.cancelTokens.single.isCancelled, isTrue);
      redirect.complete(
        shellResponse(
          status: 302,
          finalUrl: Uri.parse('https://example.com/start'),
          headers: {'location': '/next'},
        ),
      );
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      expect(redirectRelay.requests, hasLength(1));
      expect(
        (await redirectFixture.env.readTextFile(
          '/tmp/late-redirect.txt',
        )).valueOrNull,
        isNull,
      );

      final success = Completer<WebShellHttpResponse>();
      final successRelay = PendingWebShellHttpRelay(success.future);
      final successFixture = browserShell(successRelay);
      final lateWrite = (await successFixture.env.exec(
        'curl -s --max-time 0.01 -o /tmp/late-success.txt https://example.com/success',
      )).valueOrNull!;
      expect(lateWrite.exitCode, 28);
      expect(successRelay.cancelTokens.single.isCancelled, isTrue);
      success.complete(
        shellResponse(
          finalUrl: Uri.parse('https://example.com/success'),
          body: 'must not be written',
        ),
      );
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      expect(successRelay.requests, hasLength(1));
      expect(
        (await successFixture.env.readTextFile(
          '/tmp/late-success.txt',
        )).valueOrNull,
        isNull,
      );
      expect(redirectFixture.directCalls, 0);
      expect(successFixture.directCalls, 0);
    });
  });

  group('redirect policy', () {
    test(
      'curl only follows with -L and location-less 3xx stays representable',
      () async {
        final relay = FakeWebShellHttpRelay([
          shellResponse(
            status: 302,
            body: 'redirect',
            headers: {'location': '/next'},
          ),
          shellResponse(status: 304, body: 'unchanged'),
        ]);
        final fixture = browserShell(relay);
        var r = (await fixture.env.exec(
          'curl -s https://example.com/a',
        )).valueOrNull!;
        expect(r.exitCode, 0);
        expect(r.stdout, 'redirect');
        r = (await fixture.env.exec(
          'curl -s -L https://example.com/b',
        )).valueOrNull!;
        expect(r.exitCode, 0);
        expect(r.stdout, 'unchanged');
        expect(relay.requests, hasLength(2));
      },
    );

    test('initial denial stops before either transport', () async {
      final relay = FakeWebShellHttpRelay([shellResponse(body: 'forbidden')]);
      final gate = CubeNetworkGate(deniedSpec);
      final fixture = browserShell(relay, networkGate: () => gate);
      for (final command in [
        'curl -s https://denied.example/start',
        'wget -q https://denied.example/start',
      ]) {
        final r = (await fixture.env.exec(command)).valueOrNull!;
        expect(r.exitCode, isNonZero);
        expect(r.stderr, contains('denied'));
      }
      expect(relay.requests, isEmpty);
      expect(fixture.directCalls, 0);
    });

    test(
      'live revocation stops before the denied redirect relay call',
      () async {
        var revoked = false;
        final gate = CubeNetworkGate(() => revoked ? deniedSpec() : null);
        final relay = FakeWebShellHttpRelay([
          shellResponse(
            status: 302,
            headers: {'location': 'https://denied.example/next'},
          ),
        ]);
        relay.onExecute = () => revoked = true;
        final fixture = browserShell(relay, networkGate: () => gate);
        final denied = (await fixture.env.exec(
          'curl -s -L https://allowed.example/start',
        )).valueOrNull!;
        expect(revoked, isTrue);
        expect(denied.exitCode, isNonZero);
        expect(denied.stderr, contains('denied'));
        expect(relay.requests, hasLength(1));
        expect(fixture.directCalls, 0);
      },
    );

    test('loop and sixth redirect fail before another request', () async {
      final relay = FakeWebShellHttpRelay([
        shellResponse(status: 302, headers: {'location': '/start'}),
      ]);
      final fixture = browserShell(relay);
      final loop = (await fixture.env.exec(
        'curl -s -L https://example.com/start',
      )).valueOrNull!;
      expect(loop.exitCode, isNonZero);
      expect(relay.requests, hasLength(1));

      relay.responses.clear();
      relay.requests.clear();
      for (var i = 0; i < 6; i++) {
        relay.responses.add(
          shellResponse(status: 302, headers: {'location': '/hop${i + 1}'}),
        );
      }
      final sixth = (await fixture.env.exec(
        'curl -s -L https://example.com/hop0',
      )).valueOrNull!;
      expect(sixth.exitCode, isNonZero);
      expect(relay.requests, hasLength(6));
      expect(fixture.directCalls, 0);
    });

    test(
      'invalid redirect locations are honest and do not leak raw values',
      () async {
        final secretLocation = '/${'x' * 2048}';
        final relay = FakeWebShellHttpRelay([
          shellResponse(status: 302, headers: {'location': secretLocation}),
          shellResponse(status: 302, headers: {'location': '/bad\nLocation'}),
          shellResponse(status: 302, headers: {'location': 'file:///tmp/pwn'}),
        ]);
        final fixture = browserShell(relay);
        for (var i = 0; i < 3; i++) {
          final r = (await fixture.env.exec(
            'curl -s -L https://example.com',
          )).valueOrNull!;
          expect(r.exitCode, isNonZero);
          expect(r.stderr, contains('redirect'));
          expect(r.stderr, isNot(contains(secretLocation)));
        }
        expect(relay.requests, hasLength(3));
        expect(fixture.directCalls, 0);
      },
    );
  });

  group('late browser attachment', () {
    test(
      'relay attaches through secrets decorators after env construction',
      () async {
        final fixture = browserShell(const UnavailableWebShellHttpRelay());
        final env = SecretsExecutionEnv(fixture.env, const {});
        final before = (await env.exec(
          'curl -s https://example.com',
        )).valueOrNull!;
        expect(before.exitCode, isNonZero);

        final relay = FakeWebShellHttpRelay([shellResponse(body: 'attached')]);
        expect(attachWebShellHttpRelay(env, relay), isTrue);
        final after = (await env.exec(
          'curl -s https://example.com',
        )).valueOrNull!;
        expect(after.exitCode, 0, reason: after.stderr);
        expect(after.stdout, 'attached');
        expect(relay.requests, hasLength(1));
        expect(fixture.directCalls, 0);
      },
    );

    test(
      'stock shells reject browser attachment and retain direct transport',
      () async {
        var direct = 0;
        final shell = MemoryShell(
          httpClient: MockClient((request) async {
            direct++;
            return http.Response('stock', 200);
          }),
        );
        final env = MemoryExecutionEnv(cwd: '/', shell: shell);
        shell.attach(env);
        expect(
          attachWebShellHttpRelay(env, const UnavailableWebShellHttpRelay()),
          isFalse,
        );
        final r = (await env.exec('curl -s https://example.com')).valueOrNull!;
        expect(r.exitCode, 0, reason: r.stderr);
        expect(r.stdout, 'stock');
        expect(direct, 1);
      },
    );

    test(
      'cwd-relative output resolves in the stage filesystem and rejects escape',
      () async {
        final relay = FakeWebShellHttpRelay([shellResponse(body: 'relative')]);
        final fixture = browserShell(relay);
        final r = (await fixture.env.exec(
          'mkdir -p /work && cd /work && curl -s -o result.txt https://example.com',
        )).valueOrNull!;
        expect(r.exitCode, 0, reason: r.stderr);
        expect(
          (await fixture.env.readTextFile('/work/result.txt')).valueOrNull,
          'relative',
        );
        final before = relay.requests.length;
        final denied = (await fixture.env.exec(
          'cd /work && curl -s -o ../../../escape.txt https://example.com',
        )).valueOrNull!;
        expect(denied.exitCode, isNonZero);
        expect(relay.requests, hasLength(before));
        expect(fixture.directCalls, 0);
      },
    );
  });

  group('HostWebShellHttpGateway', () {
    test('executor accepts every live V1 empty and text MIME shape', () async {
      final answers = <Map<String, Object?> Function(String url)>[
        (url) => {
          'status': 302,
          'content_type': '',
          'headers': {'location': '/next'},
          'body': '',
        },
        (url) => {
          'status': 204,
          'content_type': '',
          'headers': <String, String>{},
          'body': '',
        },
        (url) => {
          'status': 200,
          'content_type': 'application/yaml; charset=utf-8',
          'headers': {'content-type': 'application/yaml; charset=utf-8'},
          'body': 'kind: test',
        },
        (url) => {
          'status': 200,
          'content_type': 'text/plain',
          'headers': <String, String>{},
          'body': 'synthesized plain',
        },
        (url) => {
          'status': 200,
          'content_type': 'image/png',
          'headers': {'content-type': 'image/png'},
          'body': 'not text',
        },
      ];
      final relay = HostWebShellHttpGateway(
        WebSearchConfig(
          hostFetchUrl: Uri.parse('https://api.aiin.by/v1/web/fetch'),
          httpClient: MockClient((request) async {
            final payload = jsonDecode(request.body) as Map<String, Object?>;
            final answer = answers.removeAt(0)(payload['url']! as String);
            final body = answer['body']! as String;
            return http.Response(
              jsonEncode({
                'v': 1,
                ...answer,
                'final_url': payload['url'],
                'redirects': 0,
                'truncated': false,
                'body_bytes': utf8.encode(body).length,
              }),
              200,
            );
          }),
        ),
      );
      final executor = WebShellGetExecutor(
        relay: relay,
        writeOutput: (_, _) async {},
      );

      var result = await executor.execute(
        ParsedWebShellGet.curl(['-s', '-L', 'https://example.com/start']),
      );
      expect(result.exitCode, 0, reason: utf8.decode(result.stderr));
      expect(result.stdout, isEmpty);
      result = await executor.execute(
        ParsedWebShellGet.curl(['-s', 'https://example.com/data.yaml']),
      );
      expect(result.exitCode, 0, reason: utf8.decode(result.stderr));
      expect(utf8.decode(result.stdout), 'kind: test');
      result = await executor.execute(
        ParsedWebShellGet.curl(['-s', 'https://example.com/plain']),
      );
      expect(result.exitCode, 0, reason: utf8.decode(result.stderr));
      expect(utf8.decode(result.stdout), 'synthesized plain');
      result = await executor.execute(
        ParsedWebShellGet.curl(['-s', 'https://example.com/image']),
      );
      expect(result.exitCode, isNonZero);
      expect(utf8.decode(result.stderr), contains('protocol'));
      expect(answers, isEmpty);
    });

    test(
      'real V1 wire carries dual markers, live Bearer and requested deadline',
      () async {
        const target = 'https://tyreg.by/catalog/tires/zima-265-35-r22/';
        const body = '<html>tyres</html>';
        final hostRequests = <http.Request>[];
        var bearer = 'boot-token';
        final hostClient = MockClient((request) async {
          hostRequests.add(request);
          return http.Response(
            jsonEncode({
              'v': 1,
              'status': 200,
              'final_url': target,
              'redirects': 0,
              'content_type': 'text/html',
              'headers': {'content-type': 'text/html; charset=utf-8'},
              'body': body,
              'truncated': false,
              'body_bytes': utf8.encode(body).length,
            }),
            200,
          );
        });
        final relay = HostWebShellHttpGateway(
          WebSearchConfig(
            httpClient: hostClient,
            hostFetchUrl: Uri.parse('https://api.aiin.by/v1/web/fetch'),
            hostBearerToken: () => bearer,
          ),
        );
        final fixture = browserShell(relay);
        bearer = 'live-token';
        final r = (await fixture.env.exec(
          "curl -s --max-time 40 -A 'Mozilla/5.0 test' "
          "-H 'Accept: text/html' -o /tmp/v1.html '$target'",
        )).valueOrNull!;
        expect(r.exitCode, 0, reason: r.stderr);
        expect(fixture.directCalls, 0);
        final request = hostRequests.single;
        expect(request.url, Uri.parse('https://api.aiin.by/v1/web/fetch'));
        expect(request.headers['X-AIN-Host-Http'], '1');
        expect(request.headers['authorization'], 'Bearer live-token');
        expect(jsonDecode(request.body), {
          'v': 1,
          'url': target,
          'method': 'GET',
          'headers': {'User-Agent': 'Mozilla/5.0 test', 'Accept': 'text/html'},
          'follow_redirects': false,
          'timeout_ms': 40000,
          'max_bytes': 1024 * 1024,
        });
        expect(
          (await fixture.env.readTextFile('/tmp/v1.html')).valueOrNull,
          body,
        );
      },
    );

    test(
      'exact host 429 is actionable, emits write-out 000, never direct',
      () async {
        final relay = HostWebShellHttpGateway(
          WebSearchConfig(
            httpClient: MockClient(
              (request) async => http.Response(
                jsonEncode({
                  'error': {
                    'type': 'rate_limited',
                    'message': 'rate limit exceeded for this credential',
                    'retry_after_s': 60,
                  },
                }),
                429,
                headers: {'retry-after': '60'},
              ),
            ),
            hostFetchUrl: Uri.parse('https://api.aiin.by/v1/web/fetch'),
          ),
        );
        final fixture = browserShell(relay);
        final r = (await fixture.env.exec(
          "curl -s -w '%{http_code}' https://example.com/rate-limited",
        )).valueOrNull!;
        expect(r.exitCode, isNonZero);
        expect(r.stdout, '000');
        expect(r.stderr, contains('web_shell'));
        expect(r.stderr, contains('HTTP 429'));
        expect(r.stderr, contains('60 seconds'));
        expect(r.stderr, contains('do not retry'));
        expect(fixture.directCalls, 0);
      },
    );

    test(
      'omitted command timeout uses the profile default, not a hidden 15s',
      () async {
        const target = 'https://example.com/slow';
        final relay = HostWebShellHttpGateway(
          WebSearchConfig(
            timeout: const Duration(seconds: 40),
            httpClient: MockClient((request) async {
              expect(jsonDecode(request.body)['timeout_ms'], 40000);
              return http.Response(
                jsonEncode({
                  'v': 1,
                  'status': 200,
                  'final_url': target,
                  'redirects': 0,
                  'content_type': 'text/plain',
                  'headers': {'content-type': 'text/plain'},
                  'body': 'ok',
                  'truncated': false,
                  'body_bytes': 2,
                }),
                200,
              );
            }),
            hostFetchUrl: Uri.parse('https://api.aiin.by/v1/web/fetch'),
          ),
        );
        final fixture = browserShell(relay);
        final r = (await fixture.env.exec(
          'wget -q https://example.com/slow',
        )).valueOrNull!;
        expect(r.exitCode, 0, reason: r.stderr);
        expect(r.stdout, 'ok');
        expect(fixture.directCalls, 0);
      },
    );
  });
}

WebShellHttpResponse shellResponse({
  int status = 200,
  Uri? finalUrl,
  int redirects = 0,
  String body = '',
  String contentType = 'text/plain',
  Map<String, String> headers = const {},
  bool truncated = false,
  int? bodyBytes,
}) => WebShellHttpResponse(
  status: status,
  finalUrl: finalUrl ?? Uri.parse('https://example.com/ignored-by-fake'),
  redirects: redirects,
  contentType: contentType,
  headers: {'content-type': contentType, ...headers},
  body: body,
  truncated: truncated,
  bodyBytes: bodyBytes ?? utf8.encode(body).length,
);

class FakeWebShellHttpRelay implements WebShellHttpRelay {
  FakeWebShellHttpRelay(this.responses);
  final List<Object> responses;
  final requests = <WebShellHttpRequest>[];
  void Function()? onExecute;

  @override
  Future<WebShellHttpResponse> execute(
    WebShellHttpRequest request, {
    CancelToken? cancelToken,
  }) async {
    requests.add(request);
    onExecute?.call();
    if (responses.isEmpty) throw StateError('no fake response queued');
    final next = responses.removeAt(0);
    if (next is WebShellHttpFailure) throw next;
    final response = next as WebShellHttpResponse;
    if (response.finalUrl.path == '/ignored-by-fake') {
      return response.copyWith(finalUrl: request.url);
    }
    return response;
  }
}

class PendingWebShellHttpRelay implements WebShellHttpRelay {
  PendingWebShellHttpRelay(this.future);
  final Future<WebShellHttpResponse> future;
  final started = Completer<void>();
  final requests = <WebShellHttpRequest>[];
  final cancelTokens = <CancelToken>[];
  @override
  Future<WebShellHttpResponse> execute(
    WebShellHttpRequest request, {
    CancelToken? cancelToken,
  }) {
    requests.add(request);
    if (cancelToken != null) cancelTokens.add(cancelToken);
    if (!started.isCompleted) started.complete();
    return future;
  }
}

class BrowserShellFixture {
  BrowserShellFixture(this.env, this._directCalls);
  final MemoryExecutionEnv env;
  final int Function() _directCalls;
  int get directCalls => _directCalls();
}

BrowserShellFixture browserShell(
  WebShellHttpRelay relay, {
  CubeNetworkGate? Function()? networkGate,
}) {
  var directCalls = 0;
  final shell = MemoryShell(
    browserWebShell: true,
    webShellRelay: relay,
    webShellNetworkGate: networkGate,
    httpClient: MockClient((request) async {
      directCalls++;
      return http.Response('DIRECT MUST NOT RUN', 500);
    }),
  );
  final env = MemoryExecutionEnv(cwd: '/', shell: shell);
  shell.attach(env);
  return BrowserShellFixture(env, () => directCalls);
}

// Keep this test independent of the cube implementation's YAML fixture graph.
CubeSpec deniedSpec() => const CubeSpec(name: 'denied');
