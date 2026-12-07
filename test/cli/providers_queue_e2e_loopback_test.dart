// gh-2661 E2E-1: the REAL CLI headless turn path against two
// instrumented loopback HTTP providers (the owner-prescribed shape).
//
// Two `HttpServer.bind(InternetAddress.loopbackIPv4, 0)` fakes carry
// request ledgers (Authorization header + body per request):
//   SELECTED — an explicit `selection: explicit` queue entry (zai wire)
//   SIBLING  — a legacy queue entry (openai-completions wire, the
//              kimi_ira-shaped wrong-provider fallback target).
//
// Pinned invariants:
//   E2E-1a — success: the prompt canary and the selected provider's key
//            reach ONLY the selected fake; the sibling records ZERO.
//   E2E-1b — selected provider fails with 401: the sibling STILL records
//            zero requests (the explicit selection is a chain
//            terminator), the CLI exits non-zero and says so.
//   E2E-1c — selected entry's key missing at boot: the build-time
//            refusal fires before ANY request leaves the process — both
//            ledgers stay empty, the failure names the repair.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

final _repoRoot = Directory.current.path;

final class _ProviderLedger {
  _ProviderLedger(this.name);

  final String name;
  final requests = <Map<String, String>>[];
  int status = 200;
  HttpServer? _server;

  String get baseUrl => 'http://${_server!.address.host}:${_server!.port}';

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server!.listen((request) async {
      final body = await utf8.decoder.bind(request).join();
      final auth = request.headers.value(HttpHeaders.authorizationHeader);
      requests.add({
        'auth': auth ?? '',
        'body': body,
        'path': request.uri.path,
        'method': request.method,
      });
      final wantsStream = body.contains('"stream"') && body.contains('true');
      String payload;
      if (status != 200) {
        payload = jsonEncode({
          'error': {'message': '$name refused (HTTP $status)'},
        });
      } else if (wantsStream) {
        String chunk(Map<String, Object?> delta, String? finish) => jsonEncode({
          'id': 'chatcmpl-e2e',
          'object': 'chat.completion.chunk',
          'model': 'served-model',
          'choices': [
            {'index': 0, 'delta': delta, 'finish_reason': finish},
          ],
        });
        payload =
            'data: ${chunk({'role': 'assistant', 'content': 'e2e-1 served by selected'}, null)}\n\n'
            'data: ${chunk(const {}, 'stop')}\n\n'
            'data: [DONE]\n\n';
      } else {
        payload = jsonEncode({
          'id': 'chatcmpl-e2e',
          'object': 'chat.completion',
          'model': 'served-model',
          'choices': [
            {
              'index': 0,
              'message': {
                'role': 'assistant',
                'content': 'e2e-1 served by $name',
              },
              'finish_reason': 'stop',
            },
          ],
          'usage': {'prompt_tokens': 1, 'completion_tokens': 1},
        });
      }
      request.response.statusCode = status;
      request.response.headers.contentType = status == 200 && wantsStream
          ? ContentType('text', 'event-stream')
          : ContentType.json;
      request.response.write(payload);
      await request.response.close();
    });
  }

  Future<void> stop() async => _server?.close(force: true);
}

Future<Map<String, String>> _fixture({required String selectedYaml}) async {
  final dir = await Directory.systemTemp.createTemp('fah2661-e2e1-');
  await Directory('${dir.path}/.fah').create(recursive: true);
  await File(
    '${dir.path}/.fah/config.yaml',
  ).writeAsString('providersQueue:\n$selectedYaml');
  await Directory('${dir.path}/sessions').create();
  return {'dir': dir.path};
}

String _queueYaml({
  required String selectedUrl,
  required String siblingUrl,
  bool selectedKey = true,
}) =>
    '  - provider_type: zai\n'
    '    provider_config:\n'
    '      model: glm-4-e2e\n'
    '      baseUrl: $selectedUrl\n'
    '${selectedKey ? '      apiKeyEnv: FA_KEY_ZAI_E2E1\n' : ''}'
    '      selection: explicit\n'
    '  - provider_type: openai-completions\n'
    '    provider_config:\n'
    '      model: kimi-2-e2e\n'
    '      baseUrl: $siblingUrl\n'
    '      apiKeyEnv: FA_KEY_KIMI_E2E1\n';

/// The child process runs with the AMBIENT runner environment (it may
/// carry its own FA_PROVIDERS_QUEUE / FA_PROVIDER_* pins — this sandbox
/// boots from one). The test queue is injected as the ENV scope, which
/// deterministically wins over any project/user yaml and over any
/// ambient queue.
String _queueEnvJson({
  required String selectedUrl,
  required String siblingUrl,
  bool selectedKey = true,
}) => jsonEncode([
  {
    'provider_type': 'zai',
    'provider_config': {
      'model': 'glm-4-e2e',
      'baseUrl': selectedUrl,
      'apiKeyEnv': 'FA_KEY_ZAI_E2E1',
      'selection': 'explicit',
    },
  },
  {
    'provider_type': 'openai-completions',
    'provider_config': {
      'model': 'kimi-2-e2e',
      'baseUrl': siblingUrl,
      'apiKeyEnv': 'FA_KEY_KIMI_E2E1',
    },
  },
]);

Future<ProcessResult> _runCli({
  required String cwd,
  required String prompt,
  required String queueEnv,
  bool selectedKey = true,
}) => Process.run(
  'dart',
  ['bin/fah.dart', '--cwd', cwd, '--session-root', '$cwd/sessions', prompt],
  workingDirectory: _repoRoot,
  environment: {
    // The AMBIENT runner env may carry its own provider pins
    // (FA_PROVIDER_CONFIG naming an apiKeyEnvVar this sandbox never sets,
    // ambient FA_PROVIDERS_QUEUE / FA_PROVIDER_MODELS) — the boot gate
    // validates those pins BEFORE the queue scope is consulted and then
    // refuses outright ("apiKeyEnvVar ... empty or missing — set it
    // before starting the harness"). This sandbox owns the provider
    // identity wholesale: strip the whole ambient FA_PROVIDER* namespace,
    // then set exactly what the test queue needs.
    for (final entry in Platform.environment.entries)
      if (!entry.key.startsWith('FA_PROVIDER')) entry.key: entry.value,
    'HOME': cwd,
    'FA_PROVIDERS_QUEUE': queueEnv,
    if (selectedKey) 'FA_KEY_ZAI_E2E1': 'sentinel-zai-e2e1',
    'FA_KEY_KIMI_E2E1': 'sentinel-kimi-e2e1',
  },
  stdoutEncoding: utf8,
  stderrEncoding: utf8,
  // Process.run merges the PARENT env back in by default
  // (includeParentEnvironment: true) — without this the ambient
  // FA_PROVIDER_CONFIG rides in over the map's strip and the child boot
  // still refuses on the runner's provider pin.
  includeParentEnvironment: false,
);

void main() {
  // The subprocess boots the REAL CLI (jit): each run compiles + boots —
  // the per-test default of 30s cannot hold it.
  group('providers-queue explicit-selection loopback E2E (gh-2661 E2E-1)', () {
    late _ProviderLedger selected;
    late _ProviderLedger sibling;

    setUp(() async {
      selected = _ProviderLedger('selected')..start();
      sibling = _ProviderLedger('sibling')..start();
    });

    tearDown(() async {
      await selected.stop();
      await sibling.stop();
    });

    test('E2E-1a: the headless turn serves ONLY the selected provider — '
        'canary + credential reach it, the sibling records zero', () async {
      final fixture = await _fixture(
        selectedYaml: _queueYaml(
          selectedUrl: selected.baseUrl,
          siblingUrl: sibling.baseUrl,
        ),
      );
      addTearDown(() => Directory(fixture['dir']!).delete(recursive: true));

      final result = await _runCli(
        cwd: fixture['dir']!,
        prompt: 'gh-2661-e2e1-canary turn',
        queueEnv: _queueEnvJson(
          selectedUrl: selected.baseUrl,
          siblingUrl: sibling.baseUrl,
        ),
      );

      expect(
        result.stdout,
        contains('e2e-1 served by selected'),
        reason: 'exit ${result.exitCode} — stderr: ${result.stderr}',
      );
      // The agentic loop may also probe /models — the CHAT request(s)
      // carry the canary and the selected entry's key.
      final chats = selected.requests
          .where((request) => request['body']!.isNotEmpty)
          .toList();
      expect(chats, hasLength(greaterThanOrEqualTo(1)));
      for (final request in chats) {
        expect(request['body'], contains('gh-2661-e2e1-canary turn'));
        expect(request['auth'], contains('sentinel-zai-e2e1'));
      }
      // The wrong-provider fallback target recorded ZERO requests.
      expect(sibling.requests, isEmpty);
    });

    test('E2E-1b: the selected provider failing with 401 sends ZERO '
        'requests to the sibling and exits with a truthful failure', () async {
      selected.status = 401;
      final fixture = await _fixture(
        selectedYaml: _queueYaml(
          selectedUrl: selected.baseUrl,
          siblingUrl: sibling.baseUrl,
        ),
      );
      addTearDown(() => Directory(fixture['dir']!).delete(recursive: true));

      final result = await _runCli(
        cwd: fixture['dir']!,
        prompt: 'gh-2661-e2e1-canary turn',
        queueEnv: _queueEnvJson(
          selectedUrl: selected.baseUrl,
          siblingUrl: sibling.baseUrl,
        ),
      );

      expect(result.exitCode, isNot(0));
      // The sibling never answered the failed selection.
      expect(sibling.requests, isEmpty);
      // The selected fake saw the attempt (its 401 caused the failure).
      expect(selected.requests, isNotEmpty);
      final combined = '${result.stdout}\n${result.stderr}';
      expect(
        combined,
        contains('401'),
        reason: 'the failure must say what happened — got: $combined',
      );
    });

    test('E2E-1c: a missing key on the explicit entry refuses the boot '
        'before any request leaves the process', () async {
      final fixture = await _fixture(
        selectedYaml: _queueYaml(
          selectedUrl: selected.baseUrl,
          siblingUrl: sibling.baseUrl,
          selectedKey: false,
        ),
      );
      addTearDown(() => Directory(fixture['dir']!).delete(recursive: true));

      final result = await _runCli(
        cwd: fixture['dir']!,
        prompt: 'gh-2661-e2e1-canary turn',
        queueEnv: _queueEnvJson(
          selectedUrl: selected.baseUrl,
          siblingUrl: sibling.baseUrl,
          selectedKey: false,
        ),
        selectedKey: false,
      );

      expect(result.exitCode, isNot(0));
      expect(selected.requests, isEmpty);
      expect(sibling.requests, isEmpty);
      final combined = '${result.stdout}\n${result.stderr}';
      expect(combined, contains('FA_KEY_ZAI_E2E1'));
      expect(combined, contains('explicitly selected'));
    });
  }, timeout: const Timeout(Duration(minutes: 6)));
}
