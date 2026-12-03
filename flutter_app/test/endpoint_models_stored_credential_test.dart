// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:fa/services/analytics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart' as http_testing;

import 'package:fa/ui/screens/endpoint_models_controller.dart';

/// gh-2597 — the provider editor quick-select fetches with the credential
/// the saved entry keeps in the secure store when the field text is empty
/// (the restarted-app scenario): the resolved credential rides ONLY the
/// fetch call, the key field stays empty, an unresolvable credential
/// names `no-credential` instead of a silent empty list, and a named
/// failure keeps a previously listed answer instead of blanking it.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // The fixture credential — the byte-scan test asserts it never leaks
  // into controller state or the report strings.
  const storedCredential = 'FA_SESSION_COOKIE_fixture_never_leaks_0123456789';

  tearDown(() {
    setModelsDispatchClientForTesting(null);
    AppAnalytics.install(null);
  });

  EndpointModelsController controllerFor({
    String Function()? fieldKey,
    Future<String?> Function()? storedCredential,
    bool Function()? entryRequiresKey,
    String? Function()? project,
    String baseUrl = 'https://org.example.com/code-assistant-api/v1',
    ModelsEndpointFetcher? overrideFetcher,
  }) {
    return EndpointModelsController(
      mutate: (fn) => fn(),
      baseUrl: () => baseUrl,
      apiKey: fieldKey ?? () => '',
      identityKind: () => null,
      fetchEnabled: () => true,
      overrideFetcher: () => overrideFetcher,
      storedCredential: storedCredential,
      entryRequiresKey: entryRequiresKey,
      project: project,
    );
  }

  group('stored credential resolution (gh-2597)', () {
    test('AC1: the resolved stored credential reaches the fetch, '
        'the field stays empty', () async {
      String? fetchedWith;
      final controller = controllerFor(
        overrideFetcher: (url, {required String apiKey}) async {
          fetchedWith = apiKey;
          return (
            ['m-1', 'm-2'],
            const <String, int>{},
            const <String, int>{},
            const <String, List<String>>{},
          );
        },
        storedCredential: () async => storedCredential,
      );

      await controller.fetch();

      expect(fetchedWith, storedCredential);
      expect(controller.models, ['m-1', 'm-2']);
      // AC1: the controller has no write path into the key field (it only
      // reads via apiKey()); the field-emptiness assertion lives in the
      // settings-level test (T8) where keyController is owned.
      // Provenance: the note names the source and the count.
      expect(controller.fetchProvenance, contains('stored credential'));
      expect(controller.fetchProvenance, contains('models: 2'));
    });

    test(
      'AC1: the field text is untouched by the fetch — the byte-scan',
      () async {
        final controller = controllerFor(
          fieldKey: () => '',
          overrideFetcher: (url, {required String apiKey}) async {
            return (
              ['m-1'],
              const <String, int>{},
              const <String, int>{},
              const <String, List<String>>{},
            );
          },
          storedCredential: () async => storedCredential,
          entryRequiresKey: () => true,
        );

        await controller.fetch();

        // AC5: no controller state carries the credential — every public
        // field scans clean.
        final stateDump =
            '${controller.models} ${controller.contextWindows} '
            '${controller.maxTokens} ${controller.inputModalities} '
            '${controller.fromBundledCatalog} ${controller.emptyReason} '
            '${controller.fetchProvenance} ${controller.loading}';
        expect(stateDump.contains(storedCredential), isFalse);
      },
    );

    test('AC2: a session key wins over the stored one', () async {
      var resolverCalled = false;
      String? fetchedWith;
      final controller = controllerFor(
        fieldKey: () => 'sk-session-key',
        overrideFetcher: (url, {required String apiKey}) async {
          fetchedWith = apiKey;
          return (
            ['m-1'],
            const <String, int>{},
            const <String, int>{},
            const <String, List<String>>{},
          );
        },
        storedCredential: () async {
          resolverCalled = true;
          return storedCredential;
        },
      );

      await controller.fetch();

      expect(fetchedWith, 'sk-session-key');
      expect(resolverCalled, isFalse);
      expect(controller.fetchProvenance, isNull);
    });

    test('AC3: an unresolvable credential on a keyed entry names '
        'no-credential and never fetches', () async {
      var fetched = false;
      final controller = controllerFor(
        overrideFetcher: (url, {required String apiKey}) async {
          fetched = true;
          return (
            const <String>[],
            const <String, int>{},
            const <String, int>{},
            const <String, List<String>>{},
          );
        },
        storedCredential: () async => '',
        entryRequiresKey: () => true,
      );

      await controller.fetch();

      expect(fetched, isFalse);
      expect(controller.models, isEmpty);
      expect(controller.emptyReason, contains('no-credential'));
      expect(controller.emptyReason, contains('key'));
    });

    test('AC3: an unresolvable credential on a keyless entry still '
        "fetches with the empty key (today's keyless path)", () async {
      String? fetchedWith;
      final controller = controllerFor(
        overrideFetcher: (url, {required String apiKey}) async {
          fetchedWith = apiKey;
          return (
            ['local-model'],
            const <String, int>{},
            const <String, int>{},
            const <String, List<String>>{},
          );
        },
        storedCredential: () async => null,
        entryRequiresKey: () => false,
      );

      await controller.fetch();

      expect(fetchedWith, '');
      expect(controller.models, ['local-model']);
      expect(controller.emptyReason, isNull);
    });

    test('AC3/E10: a throwing resolver degrades to no-credential, '
        'never crashes the fetch', () async {
      final controller = controllerFor(
        overrideFetcher: (url, {required String apiKey}) async {
          return (
            const <String>[],
            const <String, int>{},
            const <String, int>{},
            const <String, List<String>>{},
          );
        },
        storedCredential: () async =>
            throw http.ClientException('store locked'),
        entryRequiresKey: () => true,
      );

      await controller.fetch();

      expect(controller.models, isEmpty);
      expect(controller.emptyReason, contains('no-credential'));
    });

    test(
      'E1/IT-3: a named failure keeps the stale list with the reason',
      () async {
        var respond401 = false;
        final client = http_testing.MockClient((request) async {
          if (respond401) return http.Response('{"message":"expired"}', 401);
          return http.Response('[{"id":"m-1"},{"id":"m-2"}]', 200);
        });
        setModelsDispatchClientForTesting(client);
        final controller = controllerFor(
          fieldKey: () => '',
          storedCredential: () async => storedCredential,
        );

        await controller.fetch();
        expect(controller.models, ['m-1', 'm-2']);

        // The credential expires mid-session; the re-fetch 401s.
        respond401 = true;
        await controller.fetch();

        expect(
          controller.models,
          ['m-1', 'm-2'],
          reason:
              'the stale list '
              'is kept, never silently blanked',
        );
        expect(controller.emptyReason, contains('auth'));
        expect(controller.fetchProvenance, isNull);
      },
    );

    test('the project rides the dispatch (AC6 seam)', () async {
      http.Request? seen;
      final client = http_testing.MockClient((request) async {
        seen = request;
        return http.Response('[{"id":"m-1"}]', 200);
      });
      setModelsDispatchClientForTesting(client);
      final controller = controllerFor(
        fieldKey: () => 'sk-1',
        project: () => 'proj-7',
      );

      await controller.fetch();

      expect(seen!.headers['x-codemie-project'], 'proj-7');
    });

    test("a session-key fetch names nothing on success (today's path "
        'pinned)', () async {
      final client = http_testing.MockClient(
        (request) async => http.Response('[{"id":"m-1"}]', 200),
      );
      setModelsDispatchClientForTesting(client);
      final controller = controllerFor(fieldKey: () => 'sk-1');

      await controller.fetch();

      expect(controller.models, ['m-1']);
      expect(controller.fetchProvenance, isNull);
      expect(controller.emptyReason, isNull);
    });
  });
}
