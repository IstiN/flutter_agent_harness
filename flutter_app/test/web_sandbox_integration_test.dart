// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// Web sandbox integration suite for the pure-Dart [MemoryShell].
///
/// Mirrors the iOS WASM integration tests (`integration_test/` cannot run on
/// web, and `flutter test --platform chrome` can only load files from
/// `test/`): shell_builtins_test, dart_native_tools_test, wasm_archive_test,
/// sqlite_sandbox_test, plus python/qjs smokes.
///
/// Run with: `flutter test --platform chrome test/web_sandbox_integration_test.dart`
/// On the host VM `createPlatformEnv()` is the LocalExecutionEnv (real
/// processes), not the sandbox, so every test here skips unless kIsWeb.
///
/// curl/wget coverage uses a fake V1 host; the injected direct `httpClient`
/// is a poison pill proving the browser never falls back to CORS transport.
library;

import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:fa/sandbox/env_factory.dart';
import 'package:fa/sandbox/fs_persistence.dart';
import 'package:fa/sandbox/host_web_shell_http.dart';
import 'package:fa/sandbox/persistent_web_env.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

HostWebShellHttpGateway fakeV1Host(
  Map<String, Object?> Function(Map<String, Object?> request) answer, {
  List<http.Request>? log,
}) {
  return HostWebShellHttpGateway(
    WebSearchConfig(
      hostFetchUrl: Uri.parse('https://api.aiin.by/v1/web/fetch'),
      hostBearerToken: () => 'browser-session-token',
      httpClient: MockClient((request) async {
        log?.add(request);
        final payload = jsonDecode(request.body) as Map<String, Object?>;
        expect(request.headers['X-AIN-Host-Http'], '1');
        expect(
          request.headers['authorization'],
          'Bearer browser-session-token',
        );
        expect(payload['v'], 1);
        expect(payload['method'], 'GET');
        expect(payload['follow_redirects'], isFalse);
        return http.Response(
          jsonEncode(answer(payload)),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }),
    ),
  );
}

Map<String, Object?> v1Success(
  Map<String, Object?> request, {
  int status = 200,
  String body = '',
  String contentType = 'text/plain',
  Map<String, String> headers = const {},
  bool truncated = false,
  int? bodyBytes,
}) => {
  'v': 1,
  'status': status,
  'final_url': request['url'],
  'redirects': 0,
  'content_type': contentType,
  'headers': {'content-type': contentType, ...headers},
  'body': body,
  'truncated': truncated,
  'body_bytes': bodyBytes ?? utf8.encode(body).length,
};

void main() {
  Future<ShellExecResult> run(ExecutionEnv env, String command) async {
    final result = await env.exec(command);
    expect(result.isOk, isTrue, reason: result.errorOrNull.toString());
    return result.valueOrNull!;
  }

  group('web sandbox (MemoryShell) command parity', skip: !kIsWeb, () {
    test('every parity command resolves via which', () async {
      final env = await createPlatformEnv();
      for (final command in [
        'awk',
        'base64',
        'bunzip2',
        'bzip2',
        'curl',
        'diff',
        'dig',
        'file',
        'find',
        'gunzip',
        'gzip',
        'jq',
        'lua',
        'md5sum',
        'nslookup',
        'patch',
        'pip',
        'pip3',
        'printf',
        'realpath',
        'rg',
        'scp',
        'sed',
        'sftp',
        'sha1sum',
        'sha224sum',
        'sha256sum',
        'sha384sum',
        'sha512sum',
        'sqlite3',
        'ssh',
        'tar',
        'tree',
        'unxz',
        'unzip',
        'wget',
        'whois',
        'xargs',
        'xz',
        'yq',
        'zip',
      ]) {
        final r = await run(env, 'which $command');
        expect(r.exitCode, 0, reason: '$command not registered');
      }
    });

    // Mirrors integration_test/shell_builtins_test.dart.
    test(
      'cd/pwd/export/grep/realpath builtins behave like the WASM shell',
      () async {
        final env = await createPlatformEnv();

        var r = await run(
          env,
          'mkdir -p /builtins/sub && cd /builtins/sub && pwd',
        );
        expect(r.stdout.trim(), '/builtins/sub');
        r = await run(env, 'pwd');
        expect(r.stdout.trim(), '/builtins/sub');
        r = await run(env, 'cd .. && pwd');
        expect(r.stdout.trim(), '/builtins');
        r = await run(env, 'cd /nope && pwd || pwd');
        expect(r.stdout.trim(), '/builtins');

        r = await run(env, 'export FAH_GREETING=hello && echo \$FAH_GREETING');
        expect(r.stdout.trim(), 'hello');
        r = await run(env, 'echo \${FAH_GREETING} world');
        expect(r.stdout.trim(), 'hello world');
        r = await run(env, 'unset FAH_GREETING && echo "[\$FAH_GREETING]"');
        expect(r.stdout.trim(), '[]');

        await run(env, 'printf "alpha\\nBeta\\ngamma\\n" > /builtins/g.txt');
        r = await run(env, 'grep Beta /builtins/g.txt');
        expect(r.exitCode, 0);
        expect(r.stdout.trim(), 'Beta');
        r = await run(env, 'grep -i beta /builtins/g.txt');
        expect(r.stdout.trim(), 'Beta');
        r = await run(env, 'grep missing /builtins/g.txt');
        expect(r.exitCode, 1);
        r = await run(env, 'grep -c a /builtins/g.txt');
        expect(r.stdout.trim(), '3');
        r = await run(env, 'grep -q gamma /builtins/g.txt');
        expect(r.exitCode, 0);
        expect(r.stdout, isEmpty);

        await run(env, 'touch /builtins/t.txt');
        r = await run(env, 'realpath /builtins/../builtins/t.txt');
        expect(r.exitCode, 0);
        expect(r.stdout.trim(), '/builtins/t.txt');
      },
    );

    // Browser curl/wget GETs use the versioned host relay; the old direct
    // MockClient remains only as a poison pill proving no target fallback.
    test('bounded curl/wget GET against a fake V1 host', () async {
      var directCalls = 0;
      final hostLog = <http.Request>[];
      final env = await createPlatformEnv(
        httpClient: MockClient((request) async {
          directCalls++;
          return http.Response('direct must not run', 500);
        }),
        webShellRelay: fakeV1Host(
          (request) => v1Success(
            request,
            body: '<title>Example Domain</title>',
            contentType: 'text/html',
          ),
          log: hostLog,
        ),
      );

      var r = await run(env, 'curl --version');
      expect(r.exitCode, 0);
      expect(r.stdout, contains('curl'));
      expect(r.stdout, contains('Fa'));

      r = await run(env, 'curl --help');
      expect(r.exitCode, 0);
      expect(r.stdout, contains('Usage: curl'));

      r = await run(env, 'wget --version');
      expect(r.exitCode, 0);
      expect(r.stdout, contains('Wget'));

      r = await run(env, 'curl');
      expect(r.exitCode, 2);
      expect(r.stderr, contains('no URL specified'));

      r = await run(env, 'curl -s https://api.example.com/items');
      expect(r.exitCode, 0);
      expect(r.stdout, contains('Example Domain'));
      expect(r.stderr, isEmpty);

      final hostBeforeUnsupported = hostLog.length;
      r = await run(
        env,
        r'''curl -X POST -H 'Authorization: Bearer token' -d '{"name":"fah"}' https://api.example.com/items''',
      );
      expect(r.exitCode, isNonZero);
      expect(hostLog, hasLength(hostBeforeUnsupported));
      expect(directCalls, 0);

      r = await run(env, 'curl -s -o /server.txt https://api.example.com/x');
      expect(r.exitCode, 0);
      expect(r.stdout, isEmpty);
      expect(
        (await run(env, 'cat /server.txt')).stdout,
        contains('Example Domain'),
      );

      r = await run(
        env,
        'wget -q -O /builtins_example.html https://example.com',
      );
      expect(r.exitCode, 0);
      r = await run(env, 'grep -i "Example Domain" /builtins_example.html');
      expect(r.exitCode, 0);
      expect(directCalls, 0);
    });

    // pip-lite (micropip) usage/version paths are pure Dart and never load
    // pyodide, so they run offline. Subcommands that need pyodide would hit
    // the CDN and are not exercised here (see test/sandbox_pip_test.dart for
    // the orchestration coverage with a fake runner).
    test('pip usage errors and version are offline-safe', () async {
      final env = await createPlatformEnv();

      var r = await run(env, 'pip');
      expect(r.exitCode, 0);
      expect(r.stdout, contains('Usage: pip'));
      expect(r.stdout, contains('pure-Python wheels'));

      r = await run(env, 'pip --version');
      expect(r.exitCode, 0);
      expect(r.stdout, contains('micropip'));

      r = await run(env, 'pip frobnicate');
      expect(r.exitCode, 2);
      expect(r.stderr, contains('unknown command'));

      r = await run(env, "pip install '<<bad>>'");
      expect(r.exitCode, 2);
      expect(r.stderr, contains('invalid requirement'));

      r = await run(env, 'pip3 list extra-arg');
      expect(r.exitCode, 2);
    });

    // Mirrors the host netdiag coverage in memory_shell_test.dart (MockClient
    // instead of live DoH/RDAP; see the library doc comment).
    test('nslookup/dig/whois against an injected MockClient', () async {
      final env = await createPlatformEnv(
        httpClient: MockClient((request) async {
          if (request.url.host == 'cloudflare-dns.com') {
            expect(request.headers['Accept'], 'application/dns-json');
            final type = request.url.queryParameters['type'];
            if (type == 'MX') {
              return http.Response(
                '{"Status":0,"Answer":[{"name":"example.com.","type":15,'
                '"TTL":300,"data":"10 mail.example.com."}]}',
                200,
              );
            }
            final recordType = type == 'AAAA' ? 28 : 1;
            final data = type == 'AAAA'
                ? '2606:2800:220:1:248:1893:25c8:1946'
                : '93.184.216.34';
            return http.Response(
              '{"Status":0,"Answer":[{"name":"example.com.","type":$recordType,'
              '"TTL":300,"data":"$data"}]}',
              200,
            );
          }
          expect(request.url.host, 'rdap.org');
          expect(request.url.path, '/domain/example.com');
          return http.Response(
            '{"objectClassName":"domain","ldhName":"EXAMPLE.COM",'
            '"nameservers":[{"ldhName":"A.IANA-SERVERS.NET"}]}',
            200,
          );
        }),
      );

      var r = await run(env, 'nslookup example.com');
      expect(r.exitCode, 0, reason: r.stderr);
      expect(r.stdout, contains('Server:  cloudflare-dns.com'));
      expect(r.stdout, contains('Address: 93.184.216.34'));
      expect(r.stdout, contains('Address: 2606:2800:220:1:248:1893:25c8:1946'));

      r = await run(env, 'dig example.com MX');
      expect(r.exitCode, 0, reason: r.stderr);
      expect(r.stdout, contains(';; status: NOERROR'));
      expect(r.stdout, contains('IN\tMX\t10 mail.example.com.'));

      r = await run(env, 'whois example.com');
      expect(r.exitCode, 0, reason: r.stderr);
      expect(r.stdout, contains('Domain Name: EXAMPLE.COM'));
      expect(r.stdout, contains('Name Server: A.IANA-SERVERS.NET'));

      r = await run(env, 'nslookup');
      expect(r.exitCode, 2);
      expect(r.stderr, contains('usage: nslookup'));
    });

    // Exercise the actual snapshot/restore wrapper with a deterministic store;
    // fs_store.js/IndexedDB has its own script-gate tests and is not served by
    // Flutter's generated Chrome test HTML.
    test(
      'sandbox FS persists across env rebuilds via snapshot store',
      () async {
        final store = InMemoryFsSnapshotStore();
        final env = await createPlatformEnv(snapshotStore: store);
        (await env.writeFile(
          '/persisted_probe.txt',
          'survives reload',
        )).getOrThrow();
        await (env as PersistentWebExecutionEnv).flush();

        // A fresh env is what a page reload gets: restore runs before the
        // AgentService is built.
        final rebuilt = await createPlatformEnv(snapshotStore: store);
        expect(
          (await rebuilt.readTextFile('/persisted_probe.txt')).getOrThrow(),
          'survives reload',
        );

        // Leave no trace for the other tests (or the next run).
        (await rebuilt.remove('/persisted_probe.txt')).getOrThrow();
        await (rebuilt as PersistentWebExecutionEnv).flush();
      },
    );

    test(
      'incident curl and wget relay once, persist -o, and never use direct',
      () async {
        const body = '<html>зимние шины 265/35 R22</html>';
        var directCalls = 0;
        final hostLog = <http.Request>[];
        final store = InMemoryFsSnapshotStore();
        final env = await createPlatformEnv(
          snapshotStore: store,
          httpClient: MockClient((request) async {
            directCalls++;
            return http.Response('direct must not run', 500);
          }),
          webShellRelay: fakeV1Host(
            (request) =>
                v1Success(request, body: body, contentType: 'text/html'),
            log: hostLog,
          ),
        );
        final r = await run(
          env,
          'curl -s -L --max-time 40 -A "Mozilla/5.0 incident" '
          '"https://tyreg.by/catalog/tires/zima-265-35-r22/" '
          '-o /tmp/tyreg265.html; '
          'echo "265: \$(wc -c < /tmp/tyreg265.html)"',
        );
        expect(r.exitCode, 0, reason: r.stderr);
        expect(
          r.stdout,
          '265: ${utf8.encode(body).length}\n',
          reason: r.stderr,
        );
        expect(jsonDecode(hostLog.single.body)['timeout_ms'], 40000);
        expect(directCalls, 0);

        await (env as PersistentWebExecutionEnv).flush();
        final rebuilt = await createPlatformEnv(snapshotStore: store);
        expect(
          (await rebuilt.readTextFile('/tmp/tyreg265.html')).getOrThrow(),
          body,
        );
        final wget = await run(
          env,
          "wget -q -O - --header='Accept: text/html' https://example.com/twin",
        );
        expect(wget.exitCode, 0, reason: wget.stderr);
        expect(wget.stdout, body);
        expect(hostLog, hasLength(2));
        expect(directCalls, 0);
        (await rebuilt.remove('/tmp/tyreg265.html')).getOrThrow();
        await (rebuilt as PersistentWebExecutionEnv).flush();
      },
    );

    test(
      'browser without a host fails closed before either transport',
      () async {
        var directCalls = 0;
        final env = await createPlatformEnv(
          httpClient: MockClient((request) async {
            directCalls++;
            return http.Response('direct must not run', 500);
          }),
        );
        for (final command in [
          'curl -s https://example.com',
          'wget -q https://example.com',
        ]) {
          final r = await run(env, command);
          expect(r.exitCode, isNonZero);
          expect(r.stderr, contains('tools.webFetch.url'));
        }
        expect(directCalls, 0);
      },
    );

    // ssh/scp/sftp are registered on web (so `which` finds them) but always
    // exit 127: browsers cannot open raw TCP connections.
    test('ssh/scp/sftp exit 127 in the web sandbox', () async {
      final env = await createPlatformEnv();
      for (final command in [
        'ssh user@example.com echo hi',
        'scp file.txt user@example.com:/tmp/',
        'sftp user@example.com',
      ]) {
        final r = await run(env, command);
        expect(r.exitCode, 127, reason: command);
        expect(r.stderr, contains('not available in the web sandbox'));
      }
    });

    // lua is registered on web (so `which` finds it) but has no
    // browser-hosted build, so every invocation exits 127.
    test('lua exits 127 in the web sandbox', () async {
      final env = await createPlatformEnv();
      for (final command in [
        'lua -v',
        "lua -e 'print(1)'",
        'lua /script.lua',
      ]) {
        final r = await run(env, command);
        expect(r.exitCode, 127, reason: command);
        expect(r.stderr, contains('command not found'));
      }
    });

    test('jq/yq filter files and curl pipes into jq', () async {
      final env = await createPlatformEnv(
        httpClient: MockClient(
          (request) async => http.Response('direct must not run', 500),
        ),
        webShellRelay: fakeV1Host(
          (request) => v1Success(
            request,
            body: '{"result":true}',
            contentType: 'application/json',
          ),
        ),
      );
      await env.writeFile(
        '/data.json',
        '{\n'
            '  "name": "fah",\n'
            '  "tags": ["dart", "agent"],\n'
            '  "nested": {"value": 42}\n'
            '}\n',
      );

      expect(
        (await run(env, 'jq . /data.json')).stdout,
        contains('"name": "fah"'),
      );
      expect((await run(env, 'jq .name /data.json')).stdout.trim(), '"fah"');
      expect(
        (await run(env, 'jq .nested.value /data.json')).stdout.trim(),
        '42',
      );
      expect(
        (await run(env, 'jq .tags.[] /data.json')).stdout.trim().split('\n'),
        ['"dart"', '"agent"'],
      );
      expect((await run(env, 'jq .tags.length /data.json')).stdout.trim(), '2');

      await env.writeFile(
        '/data.yaml',
        'name: fah\n'
            'tags:\n'
            '  - dart\n'
            '  - agent\n'
            'nested:\n'
            '  value: 42\n',
      );
      expect(
        (await run(env, 'yq . /data.yaml')).stdout,
        contains('"name": "fah"'),
      );
      expect((await run(env, 'yq .name /data.yaml')).stdout.trim(), '"fah"');
      expect(
        (await run(env, 'yq .nested.value /data.yaml')).stdout.trim(),
        '42',
      );

      final r = await run(
        env,
        'curl -s https://api.example.com/flag | jq .result',
      );
      expect(r.exitCode, 0);
      expect(r.stdout.trim(), 'true');
    });

    // Mirrors integration_test/wasm_archive_test.dart.
    test('sed, awk, tar, gzip, zip/unzip in the web sandbox', () async {
      final env = await createPlatformEnv();
      await env.writeFile('/fruits.txt', 'cherry\napple\nbanana\napple\n');
      await env.writeFile('/words.txt', 'alpha\nbeta\ngamma\n');

      final sed = await run(env, "echo 'hello world' | sed 's/world/earth/'");
      expect(sed.stdout.trim(), 'hello earth');

      final awk = await run(
        env,
        "echo '1 2 3' | awk '{print \$1 + \$2 + \$3}'",
      );
      expect(awk.stdout.trim(), '6');

      await run(env, 'tar -cf /archive.tar /fruits.txt /words.txt');
      await run(env, 'mkdir /tar_out');
      await run(env, 'tar -xf /archive.tar -C /tar_out');
      expect(
        (await run(env, 'cat /tar_out/fruits.txt')).stdout,
        'cherry\napple\nbanana\napple\n',
      );
      await run(env, 'rm -r /tar_out /archive.tar');

      await run(env, 'cp /fruits.txt /fruits_copy.txt');
      await run(env, 'gzip /fruits_copy.txt');
      expect((await run(env, 'ls /')).stdout, contains('fruits_copy.txt.gz'));
      await run(env, 'gzip -d /fruits_copy.txt.gz');
      expect(
        (await run(env, 'cat /fruits_copy.txt')).stdout,
        'cherry\napple\nbanana\napple\n',
      );
      await run(env, 'rm /fruits_copy.txt');

      await run(env, 'zip /archive.zip /fruits.txt /words.txt');
      await run(env, 'mkdir /zip_out');
      await run(env, 'unzip /archive.zip -d /zip_out');
      expect(
        (await run(env, 'cat /zip_out/fruits.txt')).stdout,
        'cherry\napple\nbanana\napple\n',
      );
      await run(env, 'rm -r /zip_out /archive.zip');
    });

    // Mirrors the host diff/patch coverage in memory_shell_test.dart.
    test('diff exit codes and unified output in the web sandbox', () async {
      final env = await createPlatformEnv();
      await env.writeFile('/da.txt', 'one\ntwo\nthree\n');
      await env.writeFile('/db.txt', 'one\ntwo\nthree\n');

      var r = await run(env, 'diff /da.txt /db.txt');
      expect(r.exitCode, 0);
      expect(r.stdout, isEmpty);

      await env.writeFile('/db.txt', 'one\nTWO\nthree\n');
      r = await run(env, 'diff /da.txt /db.txt');
      expect(r.exitCode, 1);
      expect(r.stdout, contains('--- /da.txt\n'));
      expect(r.stdout, contains('+++ /db.txt\n'));
      expect(r.stdout, contains('@@ -1,3 +1,3 @@\n'));
      expect(r.stdout, contains('-two\n'));
      expect(r.stdout, contains('+TWO\n'));

      r = await run(env, 'diff -q /da.txt /db.txt');
      expect(r.exitCode, 1);
      expect(r.stdout, 'Files /da.txt and /db.txt differ\n');

      r = await run(env, 'diff /missing.txt /da.txt');
      expect(r.exitCode, 2);
      expect(r.stderr, contains('No such file or directory'));

      // One operand from stdin via a pipe.
      r = await run(env, "printf 'one\ntwo\nthree\n' | diff /db.txt -");
      expect(r.exitCode, 1);
      expect(r.stdout, contains('+two\n'));
    });

    test(
      'patch round-trip applies a diff to a copy in the web sandbox',
      () async {
        final env = await createPlatformEnv();
        await env.writeFile('/porig.txt', 'a\nb\nc\n');
        await env.writeFile('/pmod.txt', 'a\nB\nc\nd\n');

        await run(env, 'cp /porig.txt /pcopy.txt');
        var r = await run(env, 'diff /porig.txt /pmod.txt | patch /pcopy.txt');
        expect(r.exitCode, 0, reason: r.stderr);
        expect(r.stdout, 'patching file /pcopy.txt\n');
        r = await run(env, 'diff /pcopy.txt /pmod.txt');
        expect(r.exitCode, 0, reason: r.stdout);

        // Same again with the patch read from a file redirect.
        await run(env, 'diff /porig.txt /pmod.txt > /fix.diff');
        await run(env, 'cp /porig.txt /pcopy2.txt');
        r = await run(env, 'patch /pcopy2.txt < /fix.diff');
        expect(r.exitCode, 0, reason: r.stderr);
        r = await run(env, 'diff /pcopy2.txt /pmod.txt');
        expect(r.exitCode, 0, reason: r.stdout);

        // A hunk that does not apply fails with exit 1 and no partial write.
        await env.writeFile('/other.txt', 'completely\ndifferent\n');
        r = await run(env, 'patch /other.txt < /fix.diff');
        expect(r.exitCode, 1);
        expect(r.stderr, contains('FAILED'));
        r = await run(env, 'cat /other.txt');
        expect(r.stdout, 'completely\ndifferent\n');
      },
    );

    // Mirrors the host coverage in sandbox_utils_test.dart.
    test(
      'tree/file/xz/bzip2/base64/checksum builtins in the web sandbox',
      () async {
        final env = await createPlatformEnv();

        await run(
          env,
          'mkdir -p /u/sub && echo data > /u/sub/f.txt && echo top > /u/top.txt',
        );
        var r = await run(env, 'tree /u');
        expect(r.exitCode, 0, reason: r.stderr);
        expect(
          r.stdout,
          '/u\n├── sub\n│   └── f.txt\n└── top.txt\n\n1 directory, 2 files\n',
        );

        await env.writeBinaryFile(
          '/u/img.png',
          Uint8List.fromList(const [
            0x89,
            0x50,
            0x4e,
            0x47,
            0x0d,
            0x0a,
            0x1a,
            0x0a,
          ]),
        );
        r = await run(env, 'file /u/img.png /u/top.txt');
        expect(r.exitCode, 0, reason: r.stderr);
        expect(
          r.stdout,
          '/u/img.png: PNG image data\n/u/top.txt: ASCII text\n',
        );

        r = await run(env, "printf 'hello' | base64 | base64 -d");
        expect(r.exitCode, 0, reason: r.stderr);
        expect(r.stdout, 'hello');

        r = await run(env, "printf 'abc' | md5sum");
        expect(r.stdout, '900150983cd24fb0d6963f7d28e17f72  -\n');
        r = await run(env, "printf 'abc' | sha256sum");
        expect(
          r.stdout,
          'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad  -\n',
        );

        const payload = 'web archive round trip\n';
        // Fixtures pre-encoded with package:archive on the host: XZEncoder
        // needs CRC64, which package:archive does not implement for the
        // browser (the XZ decoder is CRC32-only and works everywhere).
        const xzFixture = [
          253,
          55,
          122,
          88,
          90,
          0,
          0,
          4,
          230,
          214,
          180,
          70,
          2,
          0,
          33,
          1,
          22,
          0,
          0,
          0,
          116,
          47,
          229,
          163,
          1,
          0,
          22,
          119,
          101,
          98,
          32,
          97,
          114,
          99,
          104,
          105,
          118,
          101,
          32,
          114,
          111,
          117,
          110,
          100,
          32,
          116,
          114,
          105,
          112,
          10,
          0,
          0,
          105,
          236,
          191,
          169,
          117,
          41,
          254,
          29,
          0,
          1,
          47,
          23,
          129,
          8,
          73,
          177,
          31,
          182,
          243,
          125,
          1,
          0,
          0,
          0,
          0,
          4,
          89,
          90,
        ];
        const bz2Fixture = [
          66,
          90,
          104,
          57,
          49,
          65,
          89,
          38,
          83,
          89,
          37,
          210,
          43,
          160,
          0,
          0,
          11,
          81,
          128,
          0,
          16,
          64,
          0,
          62,
          97,
          215,
          128,
          32,
          0,
          49,
          67,
          77,
          48,
          0,
          81,
          167,
          168,
          208,
          244,
          154,
          122,
          132,
          59,
          225,
          160,
          249,
          17,
          9,
          166,
          81,
          162,
          11,
          226,
          238,
          72,
          167,
          10,
          18,
          4,
          186,
          69,
          116,
          0,
        ];
        await env.writeBinaryFile('/u/p.txt.xz', Uint8List.fromList(xzFixture));
        r = await run(env, 'xz -d /u/p.txt.xz');
        expect(r.exitCode, 0, reason: r.stderr);
        expect((await run(env, 'cat /u/p.txt')).stdout, payload);

        await env.writeBinaryFile(
          '/u/b.txt.bz2',
          Uint8List.fromList(bz2Fixture),
        );
        r = await run(env, 'bunzip2 /u/b.txt.bz2');
        expect(r.exitCode, 0, reason: r.stderr);
        expect((await run(env, 'cat /u/b.txt')).stdout, payload);
      },
    );

    // Mirrors integration_test/sqlite_sandbox_test.dart (sql.js instead of
    // the WASI sqlite3 CLI binary).
    test('sqlite3 works in the web sandbox via sql.js', () async {
      final env = await createPlatformEnv();
      await env.exec('rm -f /demo.db');

      var r = await run(env, 'sqlite3 --version');
      expect(r.exitCode, 0, reason: r.stderr);
      expect(r.stdout, contains('3.'));

      r = await run(
        env,
        "sqlite3 /demo.db \"CREATE TABLE t(x TEXT, n INTEGER); "
        "INSERT INTO t VALUES ('hello', 42), ('world', 7);\"",
      );
      expect(r.exitCode, 0, reason: r.stderr);

      r = await run(env, 'sqlite3 /demo.db "SELECT x, n*n FROM t ORDER BY n;"');
      expect(r.exitCode, 0, reason: r.stderr);
      expect(r.stdout, contains('world|49'));
      expect(r.stdout, contains('hello|1764'));

      // The database file persists across exec calls.
      r = await run(env, 'sqlite3 /demo.db "SELECT count(*) FROM t;"');
      expect(r.exitCode, 0, reason: r.stderr);
      expect(r.stdout.trim(), '2');

      // SQL from stdin via a pipe (in-memory database).
      r = await run(env, 'echo "SELECT 40 + 2;" | sqlite3');
      expect(r.exitCode, 0, reason: r.stderr);
      expect(r.stdout.trim(), '42');

      // A syntax error surfaces with a non-zero exit code.
      r = await run(env, 'sqlite3 /demo.db "SELEC nonsense;"');
      expect(r.exitCode, isNot(0));
      expect(r.stderr, contains('error'));
    }, timeout: const Timeout(Duration(seconds: 180)));

    // Mirrors integration_test/qjs_sandbox_test.dart (smoke level; the full
    // coverage lives in web_interpreters_test.dart).
    test('qjs smoke in the web sandbox', () async {
      final env = await createPlatformEnv();
      var r = await run(env, "qjs -e 'console.log(6 * 7)'");
      expect(r.exitCode, 0, reason: r.stderr);
      expect(r.stdout.trim(), '42');

      r = await run(env, "js -e 'console.log(JSON.stringify({ok:true}))'");
      expect(r.exitCode, 0, reason: r.stderr);
      expect(r.stdout, contains('"ok":true'));
    }, timeout: const Timeout(Duration(seconds: 120)));

    // Mirrors integration_test/python_sandbox_test.dart (smoke level).
    test('python3 smoke in the web sandbox', () async {
      final env = await createPlatformEnv();
      var r = await run(env, 'python3 --version');
      expect(r.exitCode, 0, reason: r.stderr);
      expect(r.stdout, contains('3.'));

      r = await run(env, "python3 -c 'print(6 * 7)'");
      expect(r.exitCode, 0, reason: r.stderr);
      expect(r.stdout.trim(), '42');
    }, timeout: const Timeout(Duration(seconds: 180)));
  });
}
