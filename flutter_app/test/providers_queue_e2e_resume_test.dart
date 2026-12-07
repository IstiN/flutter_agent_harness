// gh-2661 E2E-2: the APP-side session across restart/resume against two
// instrumented loopback HTTP providers (the owner-prescribed two-server
// request-ledger invariant, exercised through the app's own persistence
// and resolution layers + the REAL queue lane).
//
// Layers driven here:
//   persistence — the app editor's writeAppProviderQueue (the exact seam
//       the settings queue editor calls) persists `selection: explicit`.
//   restart     — a fresh resolveAppProviderQueue re-resolves the yaml
//       byte-identically (the explicit marker, urls, key names survive).
//   resume      — the REAL queue lane (ProviderQueueRuntime.build with
//       real providerStreamFunction HTTP adapters) serves the resumed
//       session: the canary + credential reach ONLY the selected fake;
//       the legacy sibling records ZERO requests — including when the
//       selected provider fails with 401.
//   corrupt     — a hand-corrupted explicit queue fails the resume
//       VISIBLY (the entry is named, no provider serves).
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:fa/services/providers_queue_loader_io.dart';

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
      requests.add({
        'auth': request.headers.value(HttpHeaders.authorizationHeader) ?? '',
        'body': body,
        'path': request.uri.path,
        'method': request.method,
      });
      final wantsStream =
          body.contains('"stream"') && body.contains('true');
      String payload;
      if (status != 200) {
        payload = jsonEncode({
          'error': {'message': '$name refused (HTTP $status)'},
        });
      } else if (wantsStream) {
        String chunk(Map<String, Object?> delta, String? finish) =>
            jsonEncode({
              'id': 'chatcmpl-e2e2',
              'object': 'chat.completion.chunk',
              'model': 'glm-4-e2e',
              'choices': [
                {'index': 0, 'delta': delta, 'finish_reason': finish},
              ],
            });
        payload =
            'data: ${chunk({
              'role': 'assistant',
              'content': 'e2e-2 served by $name',
            }, null)}\n\n'
            'data: ${chunk(const {}, 'stop')}\n\n'
            'data: [DONE]\n\n';
      } else {
        payload = jsonEncode({
          'id': 'chatcmpl-e2e2',
          'object': 'chat.completion',
          'model': 'glm-4-e2e',
          'choices': [
            {
              'index': 0,
              'message': {
                'role': 'assistant',
                'content': 'e2e-2 served by $name',
              },
              'finish_reason': 'stop',
            },
          ],
          'usage': {'prompt_tokens': 1, 'completion_tokens': 1},
        });
      }
      request.response.statusCode = status;
      request.response.headers.contentType =
          status == 200 && wantsStream
              ? ContentType('text', 'event-stream')
              : ContentType.json;
      request.response.write(payload);
      await request.response.close();
    });
  }

  Future<void> stop() async {
    await _server?.close(force: true);
  }
}

ProviderQueueEntry _selectedEntry(String url) => ProviderQueueEntry(
  providerType: 'zai',
  model: 'glm-4-e2e',
  baseUrl: url,
  apiKeyEnv: 'FA_KEY_ZAI_E2E2',
  selectionExplicit: true,
);

ProviderQueueEntry _siblingEntry(String url) => ProviderQueueEntry(
  providerType: 'openai-completions',
  model: 'kimi-2-e2e',
  baseUrl: url,
  apiKeyEnv: 'FA_KEY_KIMI_E2E2',
);

ProviderQueueRuntime _runtime(
  ProviderQueueResolution resolution, {
  required Map<String, String> secrets,
}) => ProviderQueueRuntime.build(
  resolution,
  secrets: secrets,
  policy: const ModelRolesRetryPolicy(retriesPerEntry: 0),
  // The REAL provider adapters dial the loopback fakes over HTTP.
  streamFactory: (kind, apiKey) =>
      providerStreamFunction(kind, apiKey),
);

void main() {
  test(
    'E2E-2: the explicit selection survives app restart and the resumed '
    'session serves ONLY the selected provider (sibling records zero)',
    () async {
      final selected = _ProviderLedger('selected')..start();
      final sibling = _ProviderLedger('sibling')..start();
      addTearDown(() async {
        await selected.stop();
        await sibling.stop();
      });

      final projectDir =
          await Directory.systemTemp.createTemp('fah2661-e2e2-');
      addTearDown(() => projectDir.delete(recursive: true));

      // Session 1 — the app editor persists the queue (picker-shaped
      // entries: the explicit marker rides the write).
      await writeAppProviderQueue(
        [_selectedEntry(selected.baseUrl), _siblingEntry(sibling.baseUrl)],
        layer: ProviderQueueScope.project,
        projectDir: projectDir.path,
        homeDir: '${projectDir.path}/home',
        environment: const {},
      );

      // Restart — a fresh resolution reads the persisted yaml back.
      final resumed = resolveAppProviderQueue(
        projectDir: projectDir.path,
        homeDir: '${projectDir.path}/home',
        environment: const {},
      );
      expect(resumed.entries, hasLength(2));
      expect(resumed.entries.first.selectionExplicit, isTrue);
      expect(resumed.entries.first.baseUrl, selected.baseUrl);
      expect(resumed.entries.first.apiKeyEnv, 'FA_KEY_ZAI_E2E2');
      expect(resumed.entries.last.selectionExplicit, isFalse);

      // Resume — the real lane serves the resumed session's turn.
      final runtime = _runtime(
        resumed,
        secrets: const {
          'FA_KEY_ZAI_E2E2': 'sentinel-zai-e2e2',
          'FA_KEY_KIMI_E2E2': 'sentinel-kimi-e2e2',
        },
      );
      final events = await runtime.streamFunction
          .call(runtime.streamFunction.currentModel, const Context(messages: []))
          .toList();

      expect(
        events.whereType<DoneEvent>(),
        hasLength(1),
        reason: 'the resumed session served the turn via the selection — '
            'events: ${events.map((event) => event.runtimeType).toList()} '
            'errors: ${events.whereType<ErrorEvent>().map((event) => event.error.errorMessage).toList()}',
      );
      expect(selected.requests, hasLength(1));
      expect(
        selected.requests.single['auth'],
        contains('sentinel-zai-e2e2'),
        reason: 'the SELECTED entry key rode the request',
      );
      expect(
        sibling.requests,
        isEmpty,
        reason: 'the unselected sibling recorded ZERO requests',
      );
      await sibling.stop();
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'E2E-2b: the selected provider failing across a restart still sends '
    'ZERO requests to the sibling — the resume fails visibly',
    () async {
      final selected = _ProviderLedger('selected')
        ..status = 401
        ..start();
      final sibling = _ProviderLedger('sibling')..start();
      addTearDown(() async {
        await selected.stop();
        await sibling.stop();
      });

      final projectDir =
          await Directory.systemTemp.createTemp('fah2661-e2e2b-');
      addTearDown(() => projectDir.delete(recursive: true));

      await writeAppProviderQueue(
        [_selectedEntry(selected.baseUrl), _siblingEntry(sibling.baseUrl)],
        layer: ProviderQueueScope.project,
        projectDir: projectDir.path,
        homeDir: '${projectDir.path}/home',
        environment: const {},
      );

      final resumed = resolveAppProviderQueue(
        projectDir: projectDir.path,
        homeDir: '${projectDir.path}/home',
        environment: const {},
      );
      final runtime = _runtime(
        resumed,
        secrets: const {
          'FA_KEY_ZAI_E2E2': 'sentinel-zai-e2e2',
          'FA_KEY_KIMI_E2E2': 'sentinel-kimi-e2e2',
        },
      );

      final events = await runtime.streamFunction
          .call(runtime.streamFunction.currentModel, const Context(messages: []))
          .toList();

      final errors = events.whereType<ErrorEvent>().toList();
      expect(errors, hasLength(1), reason: 'the selection FAILED visibly');
      expect(selected.requests, hasLength(1));
      expect(
        sibling.requests,
        isEmpty,
        reason: 'a failed explicit selection never serves the sibling',
      );
      await sibling.stop();
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'E2E-2c: a corrupted explicit queue fails the resume loudly naming '
    'the entry — no provider serves, no silent substitution',
    () async {
      final selected = _ProviderLedger('selected')..start();
      final sibling = _ProviderLedger('sibling')..start();
      addTearDown(() async {
        await selected.stop();
        await sibling.stop();
      });

      final projectDir =
          await Directory.systemTemp.createTemp('fah2661-e2e2c-');
      addTearDown(() => projectDir.delete(recursive: true));
      final dir = await Directory(
        '${projectDir.path}/.fah',
      ).create(recursive: true);
      // Hand-corrupted: the explicit entry names a key that does not
      // exist (the pinned credential is missing on resume).
      await File('${dir.path}/config.yaml').writeAsString(
        'providersQueue:\n'
        '  - provider_type: zai\n'
        '    provider_config:\n'
        '      model: glm-4-e2e\n'
        '      baseUrl: ${selected.baseUrl}\n'
        '      apiKeyEnv: FA_KEY_MISSING_E2E2C\n'
        '      selection: explicit\n'
        '  - provider_type: openai-completions\n'
        '    provider_config:\n'
        '      model: kimi-2-e2e\n'
        '      baseUrl: ${sibling.baseUrl}\n'
        '      apiKeyEnv: FA_KEY_KIMI_E2E2\n',
      );

      final resumed = resolveAppProviderQueue(
        projectDir: projectDir.path,
        homeDir: '${projectDir.path}/home',
        environment: const {},
      );
      expect(resumed.entries.first.selectionExplicit, isTrue);

      expect(
        () => _runtime(
          resumed,
          secrets: const {'FA_KEY_KIMI_E2E2': 'sentinel-kimi-e2e2'},
        ),
        throwsA(
          isA<ConfigException>().having(
            (error) => error.message,
            'message',
            contains('explicitly selected'),
          ),
        ),
        reason: 'the missing pinned credential fails the resume loudly',
      );
      expect(selected.requests, isEmpty);
      expect(sibling.requests, isEmpty);
      await sibling.stop();
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
