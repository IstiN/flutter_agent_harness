// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

// Unit tests for the GitHub Copilot provider adapter: the token exchange,
// the mandatory Copilot headers, the token manager, and the
// openai-completions wrapper (`streamCopilot`).
//
// Protocol facts per docs/goals/copilot_provider.md (migrated from
// copilot-proxy-go). No real network: `http.testing` mocks only.
//
// Stream tests pass DISTINCT `githubToken`s so each gets its own
// [CopilotTokenManager] from the per-token registry (no cross-test cache).
import 'dart:async';
import 'dart:convert';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart' as http_testing;
import 'package:test/test.dart';

final _baseNow = DateTime.utc(2026, 1, 1);

String exchangeJson({
  required String token,
  required int expiresAt,
  String? endpointsApi,
}) => jsonEncode({
  'token': token,
  'expires_at': expiresAt,
  'refresh_in': 1500,
  if (endpointsApi != null) 'endpoints': {'api': endpointsApi},
});

final copilotModel = Model(
  id: 'gpt-4.1',
  api: 'openai-completions',
  provider: 'copilot',
  baseUrl: 'https://api.githubcopilot.com',
  input: const ['text', 'image'],
  contextWindow: 1000000,
  maxTokens: 32768,
);

Model textOnlyModel() => Model(
  id: 'gpt-4.1',
  api: 'openai-completions',
  provider: 'copilot',
  baseUrl: 'https://api.githubcopilot.com',
  input: const ['text'],
  contextWindow: 1000000,
  maxTokens: 32768,
);

Context simpleContext() =>
    Context(messages: [UserMessage.text('hi', timestamp: DateTime.utc(2026))]);

Context imageContext() => Context(
  messages: [
    UserMessage(
      content: const [
        TextContent(text: 'what is this'),
        ImageContent(data: 'aGk=', mimeType: 'image/png'),
      ],
      timestamp: DateTime.utc(2026),
    ),
  ],
);

String sseChunk(Map<String, dynamic> json) => 'data: ${jsonEncode(json)}\n\n';

const _doneChunk = 'data: [DONE]\n\n';

String chatSse({String text = 'Hel lo'}) =>
    sseChunk({
      'id': 'chatcmpl-1',
      'model_picker_enabled': true,
      'choices': [
        {
          'delta': {'content': text.substring(0, 3)},
        },
      ],
    }) +
    sseChunk({
      'id': 'chatcmpl-1',
      'model_picker_enabled': true,
      'choices': [
        {
          'delta': {'content': text.substring(3)},
        },
      ],
    }) +
    sseChunk({
      'id': 'chatcmpl-1',
      'model_picker_enabled': true,
      'choices': [
        {'delta': {}, 'finish_reason': 'stop'},
      ],
    }) +
    _doneChunk;

/// An accept-then-truncate SSE (issue #2327): a 200 stream that carries a
/// data chunk but closes BEFORE the finish_reason chunk — nothing
/// observable streamed, so the adapter raises the cut-transport
/// truncation error (`stream ended without finish_reason`, issue #312).
String truncatingSse() =>
    sseChunk({
      'id': 'chatcmpl-1',
      'choices': [
        {
          'delta': {'role': 'assistant'},
        },
      ],
    }) +
    _doneChunk;

/// The tolerated silent-truncation shape: content deltas stream, then the
/// SSE closes without a finish_reason — the adapter keeps the natural
/// stop and flags the message via `errorMessage`.
String silentlyTruncatedSse() =>
    sseChunk({
      'id': 'chatcmpl-1',
      'choices': [
        {
          'delta': {'content': 'Hel'},
        },
      ],
    }) +
    sseChunk({
      'id': 'chatcmpl-1',
      'choices': [
        {
          'delta': {'content': ' lo'},
        },
      ],
    }) +
    _doneChunk;

/// A shared-client factory product that mimics `IOClient.close()`'s
/// force-abort semantics (the http package's close kicks in-flight
/// requests): records the close, and an in-flight send that resumes after
/// a close fails the way an aborted connection would — the regression
/// harness for the heal recycle's no-close generation swap (#2327 review r2).
final class _HealSpyClient extends http.BaseClient {
  _HealSpyClient(this._inner);

  final http.Client _inner;

  var closed = false;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      _inner.send(request);

  @override
  void close() {
    closed = true;
    _inner.close();
  }
}

/// Case-insensitive header lookup (the mock keeps the keys we set; only
/// real transports normalize case).
String? hdr(http.BaseRequest request, String name) {
  for (final entry in request.headers.entries) {
    if (entry.key.toLowerCase() == name) return entry.value;
  }
  return null;
}

http.StreamedResponse sseResponse(String body, [int status = 200]) =>
    http.StreamedResponse(
      Stream.value(utf8.encode(body)),
      status,
      headers: {'content-type': 'text/event-stream'},
    );

http.StreamedResponse emptyResponse(int status) =>
    http.StreamedResponse(Stream.value(utf8.encode('')), status);

/// A mock Copilot backend: routes the token-exchange GET (api.github.com)
/// and the chat-completions POST (api.githubcopilot.com), counting calls
/// and recording requests for header assertions.
final class FakeCopilotBackend {
  FakeCopilotBackend({
    this.expiresAt,
    this.chatHandler,
    this.exchangeStatus = 200,
    this.exchangeBody = '{"message": "bad credentials"}',
    this.endpointsApi,
  });

  /// Unix seconds for the exchanged token; defaults to now + 30 min.
  int? expiresAt;

  /// Non-200 exchange status (e.g. 401 = dead GitHub token).
  int exchangeStatus;

  /// The response body for a non-200 exchange (the geo-restriction 403
  /// tests embed GitHub's trade_restricted_country payload here).
  String exchangeBody;

  /// Custom token strings per exchange call (default `cop-<n>`) — the
  /// proxy-ep derivation tests embed the tenant host here.
  String Function(int exchangeCalls)? tokenFactory;

  /// The exchange payload's `endpoints.api` (gh-2600) — the account API
  /// host GitHub names for this credential; null keeps the field absent.
  String? endpointsApi;

  /// Returns the response for a chat-completions POST.
  Future<http.StreamedResponse> Function(http.BaseRequest request)? chatHandler;

  var exchangeCalls = 0;
  var chatCalls = 0;
  final chatRequests = <http.BaseRequest>[];

  http.Client client() => http_testing.MockClient.streaming((
    request,
    requestBody,
  ) async {
    if (request.url.host == 'api.github.com') {
      exchangeCalls++;
      if (exchangeStatus != 200) {
        return http.StreamedResponse(
          Stream.value(utf8.encode(exchangeBody)),
          exchangeStatus,
        );
      }
      return http.StreamedResponse(
        Stream.value(
          utf8.encode(
            exchangeJson(
              token: tokenFactory?.call(exchangeCalls) ?? 'cop-$exchangeCalls',
              expiresAt:
                  expiresAt ?? _baseNow.millisecondsSinceEpoch ~/ 1000 + 1800,
              endpointsApi: endpointsApi,
            ),
          ),
        ),
        200,
      );
    }
    chatCalls++;
    chatRequests.add(request);
    return chatHandler!(request);
  });
}

AssistantMessage _assistantTurn() => AssistantMessage(
  content: const [TextContent(text: 'previous answer')],
  api: 'openai-completions',
  provider: 'copilot',
  model: 'gpt-4.1',
  usage: Usage.zero,
  stopReason: StopReason.stop,
  timestamp: DateTime.utc(2026),
);

CopilotTokenManager _manager(
  FakeCopilotBackend backend, {
  DateTime Function()? now,
}) => CopilotTokenManager(
  githubToken: 'gh-1',
  client: backend.client(),
  now: now,
);

void main() {
  group('isCopilotBaseUrl', () {
    test('the real Copilot API hosts and the apex domain match', () {
      expect(isCopilotBaseUrl(copilotIndividualBaseUrl), isTrue);
      expect(isCopilotBaseUrl(copilotBusinessBaseUrl), isTrue);
      expect(isCopilotBaseUrl(copilotEnterpriseBaseUrl), isTrue);
      expect(isCopilotBaseUrl('https://githubcopilot.com/v1'), isTrue);
    });

    test('a host merely ENDING in the suffix is not a Copilot endpoint '
        '(dot boundary)', () {
      expect(isCopilotBaseUrl('https://notgithubcopilot.com/v1'), isFalse);
      expect(isCopilotBaseUrl('https://fakegithubcopilot.com'), isFalse);
      expect(isCopilotBaseUrl('https://xgithubcopilot.com.evil.test'), isFalse);
    });

    test('unparseable input is not a Copilot endpoint', () {
      expect(isCopilotBaseUrl(''), isFalse);
    });
  });

  group('fetchCopilotApiToken', () {
    test(
      'exchanges the GitHub token with the editor identity headers',
      () async {
        http.BaseRequest? captured;
        final client = http_testing.MockClient((request) async {
          captured = request;
          return http.Response(
            exchangeJson(token: 'cop-1', expiresAt: 1900000000),
            200,
          );
        });

        final token = await fetchCopilotApiToken(
          githubToken: 'gh-1',
          client: client,
        );

        final request = captured!;
        expect(request.method, 'GET');
        expect(
          request.url,
          Uri.parse('https://api.github.com/copilot_internal/v2/token'),
        );
        expect(hdr(request, 'authorization'), 'Bearer gh-1');
        expect(hdr(request, 'accept'), 'application/json');
        expect(hdr(request, 'editor-version'), 'vscode/1.109.3');
        expect(hdr(request, 'editor-plugin-version'), 'copilot-chat/0.37.6');
        expect(hdr(request, 'user-agent'), 'GitHubCopilotChat/0.37.6');
        expect(hdr(request, 'copilot-integration-id'), 'vscode-chat');

        expect(token.token, 'cop-1');
        expect(
          token.expiresAt,
          DateTime.fromMillisecondsSinceEpoch(1900000000 * 1000, isUtc: true),
        );
        expect(token.refreshIn, 1500);
      },
    );

    test('a 401 names the dead GitHub token and the re-auth flow', () async {
      final client = http_testing.MockClient(
        (_) async => http.Response('{"message": "Bad credentials"}', 401),
      );

      await expectLater(
        fetchCopilotApiToken(githubToken: 'dead', client: client),
        throwsA(
          isA<CopilotAuthException>()
              .having(
                (e) => e.message,
                'message',
                contains('/provider copilot'),
              )
              .having((e) => e.message, 'message', contains('401')),
        ),
      );
    });

    test(
      'a fine-grained PAT exchanges normally when GitHub accepts it',
      () async {
        http.BaseRequest? captured;
        final client = http_testing.MockClient((request) async {
          captured = request;
          return http.Response(
            exchangeJson(token: 'cop-fg', expiresAt: 1900000000),
            200,
          );
        });

        // Official Copilot CLI docs: fine-grained PATs (v2) WITH the
        // "Copilot Requests" permission are a supported token type — the
        // github_pat_ prefix alone must never reject before the exchange.
        final token = await fetchCopilotApiToken(
          githubToken: 'github_pat_FINEGRAINED',
          client: client,
        );

        expect(captured, isNotNull);
        expect(token.token, 'cop-fg');
      },
    );

    test(
      'a 404 names the Copilot Requests permission and the causes',
      () async {
        final client = http_testing.MockClient(
          (_) async => http.Response(
            '{"documentation_url":"https://docs.github.com/rest",'
            '"message":"Not Found","status":"404"}',
            404,
          ),
        );

        await expectLater(
          fetchCopilotApiToken(githubToken: 'ghu_no_access', client: client),
          throwsA(
            isA<CopilotAuthException>().having(
              (e) => e.message,
              'message',
              allOf(
                contains('404'),
                contains('Copilot Requests'),
                contains('github_pat_'),
                contains('device flow'),
              ),
            ),
          ),
        );
      },
    );

    test('other failures carry the response body', () async {
      final client = http_testing.MockClient(
        (_) async => http.Response('rate limited', 429),
      );

      await expectLater(
        fetchCopilotApiToken(githubToken: 'gh', client: client),
        throwsA(
          isA<CopilotAuthException>().having(
            (e) => e.message,
            'message',
            contains('rate limited'),
          ),
        ),
      );
    });

    test('an embedded body is capped for the one-line diagnostics', () async {
      // gh-1990 review: the exchange message now reaches five single-line
      // UI surfaces (fetch notes, connect sheet, the app model field…) —
      // a misconfigured base URL serving an HTML page must not flood
      // them with an unbounded blob.
      final client = http_testing.MockClient(
        (_) async => http.Response('x' * 500, 429),
      );

      await expectLater(
        fetchCopilotApiToken(githubToken: 'gh', client: client),
        throwsA(
          isA<CopilotAuthException>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('x' * 200),
              isNot(contains('x' * 201)),
              endsWith('…'),
            ),
          ),
        ),
      );
    });
  });

  group('fetchGitHubLogin', () {
    test('GETs the authenticated user and returns the login', () async {
      http.BaseRequest? captured;
      final client = http_testing.MockClient((request) async {
        captured = request;
        return http.Response('{"login": "octocat"}', 200);
      });

      final login = await fetchGitHubLogin(githubToken: 'gh-1', client: client);

      expect(login, 'octocat');
      expect(captured!.url, Uri.parse('https://api.github.com/user'));
      expect(hdr(captured!, 'authorization'), 'token gh-1');
      expect(hdr(captured!, 'accept'), 'application/json');
    });

    test('a non-200 carries the status and body', () async {
      final client = http_testing.MockClient(
        (_) async => http.Response('{"message": "Bad credentials"}', 401),
      );

      await expectLater(
        fetchGitHubLogin(githubToken: 'dead', client: client),
        throwsA(
          isA<CopilotAuthException>().having(
            (e) => e.message,
            'message',
            contains('401'),
          ),
        ),
      );
    });

    test('an unexpected shape names the response', () async {
      final client = http_testing.MockClient(
        (_) async => http.Response('{}', 200),
      );

      await expectLater(
        fetchGitHubLogin(githubToken: 'gh', client: client),
        throwsA(isA<CopilotAuthException>()),
      );
    });
  });

  group('copilotApiHeaders', () {
    test('carries the mandatory Copilot headers', () {
      final headers = copilotApiHeaders(copilotToken: 'cop-1');

      expect(headers['authorization'], 'Bearer cop-1');
      expect(headers['content-type'], 'application/json');
      expect(headers['copilot-integration-id'], 'vscode-chat');
      expect(headers['editor-version'], 'vscode/1.109.3');
      expect(headers['editor-plugin-version'], 'copilot-chat/0.37.6');
      expect(headers['user-agent'], 'GitHubCopilotChat/0.37.6');
      expect(headers['openai-intent'], 'conversation-agent');
      expect(headers['x-github-api-version'], '2025-10-01');
      expect(headers['x-request-id'], isNotEmpty);
      expect(headers['x-vscode-user-agent-library-version'], 'electron-fetch');
    });

    test('mints a fresh request id per call', () {
      final first = copilotApiHeaders(copilotToken: 'cop-1');
      final second = copilotApiHeaders(copilotToken: 'cop-1');
      expect(first['x-request-id'], isNot(second['x-request-id']));
    });
  });

  group('copilotInitiatorFor', () {
    test('agent when the last message is assistant or toolResult', () {
      expect(
        copilotInitiatorFor([
          UserMessage.text('hi', timestamp: DateTime.utc(2026)),
          _assistantTurn(),
        ]),
        'agent',
      );
      expect(
        copilotInitiatorFor([
          _assistantTurn(),
          ToolResultMessage(
            toolCallId: 't1',
            toolName: 'bash',
            content: const [TextContent(text: 'ok')],
            isError: false,
            timestamp: DateTime.utc(2026),
          ),
        ]),
        'agent',
      );
    });

    test('user when the last message is user or there are none', () {
      expect(
        copilotInitiatorFor([
          _assistantTurn(),
          UserMessage.text('next', timestamp: DateTime.utc(2026)),
        ]),
        'user',
      );
      expect(copilotInitiatorFor(const []), 'user');
    });
  });

  group('CopilotTokenManager', () {
    test('caches the token until the refresh lead', () async {
      var now = _baseNow;
      final backend = FakeCopilotBackend()
        ..chatHandler = (_) async => sseResponse('');
      final manager = _manager(backend, now: () => now);

      expect(await manager.get(), 'cop-1');
      now = now.add(const Duration(minutes: 25));
      expect(await manager.get(), 'cop-1');
      expect(backend.exchangeCalls, 1); // valid beyond the 2 min lead
    });

    test('refreshes two minutes before expiry', () async {
      var now = _baseNow;
      final backend = FakeCopilotBackend()
        ..chatHandler = (_) async => sseResponse('');
      final manager = _manager(backend, now: () => now);

      await manager.get();
      now = now.add(const Duration(minutes: 28, seconds: 30));
      expect(await manager.get(), 'cop-2');
      expect(backend.exchangeCalls, 2);
    });

    test('exchanges at most once per min spacing', () async {
      var now = _baseNow;
      final backend = FakeCopilotBackend(
        // A token that dies quickly — the only case where the spacing rule
        // bites (a fresh 30 min token stays usable well past the spacing).
        expiresAt: _baseNow.millisecondsSinceEpoch ~/ 1000 + 10,
      )..chatHandler = (_) async => sseResponse('');
      final manager = _manager(backend, now: () => now);

      await manager.get();
      now = now.add(const Duration(seconds: 10));
      expect(await manager.get(), 'cop-1'); // spacing keeps the cached token
      expect(backend.exchangeCalls, 1);
      now = now.add(const Duration(seconds: 25)); // 35s since the exchange
      expect(await manager.get(), 'cop-2');
      expect(backend.exchangeCalls, 2);
    });

    test('single-flights concurrent gets into one exchange', () async {
      var exchangeCalls = 0;
      final exchangeGate = Completer<void>();
      final client = http_testing.MockClient((request) async {
        exchangeCalls++;
        await exchangeGate.future;
        return http.Response(
          exchangeJson(token: 'cop-1', expiresAt: 1900000000),
          200,
        );
      });
      final manager = CopilotTokenManager(githubToken: 'gh-1', client: client);

      final tokensFuture = Future.wait(<Future<String>>[
        manager.get(),
        manager.get(),
        manager.get(),
      ]);
      exchangeGate.complete();
      final tokens = await tokensFuture;

      expect(exchangeCalls, 1);
      expect(tokens, everyElement('cop-1'));
    });

    test('invalidate forces an immediate re-exchange', () async {
      final backend = FakeCopilotBackend()
        ..chatHandler = (_) async => sseResponse('');
      final manager = _manager(backend);

      await manager.get();
      manager.invalidate();
      expect(await manager.get(), 'cop-2');
      expect(backend.exchangeCalls, 2);
    });

    test(
      'registerStreamEnd arms on consecutive truncations and rate-bounds the heal',
      () async {
        var now = _baseNow;
        final backend = FakeCopilotBackend()
          ..chatHandler = (_) async => sseResponse('');
        final manager = _manager(backend, now: () => now);

        expect(await manager.get(), 'cop-1');
        expect(
          manager.registerStreamEnd(truncationClass: true),
          CopilotTruncationHeal.none,
        );
        expect(
          manager.registerStreamEnd(truncationClass: true),
          CopilotTruncationHeal.none,
        );
        // A clean end resets the CONSECUTIVE streak.
        expect(
          manager.registerStreamEnd(truncationClass: false),
          CopilotTruncationHeal.none,
        );
        expect(
          manager.registerStreamEnd(truncationClass: true),
          CopilotTruncationHeal.none,
        );
        expect(
          manager.registerStreamEnd(truncationClass: true),
          CopilotTruncationHeal.none,
        );
        expect(
          manager.registerStreamEnd(truncationClass: true),
          CopilotTruncationHeal.fire,
        );

        // The heal happened moments ago: further truncations throttle
        // (the oversized-context border case — no exchange loops).
        now = now.add(const Duration(minutes: 1));
        expect(
          manager.registerStreamEnd(truncationClass: true),
          CopilotTruncationHeal.throttled,
        );
        // Past the window: the next threshold crossing fires again.
        now = now.add(const Duration(minutes: 5));
        expect(
          manager.registerStreamEnd(truncationClass: true),
          CopilotTruncationHeal.fire,
        );
      },
    );

    test('PAT mode never arms the heal', () async {
      final manager = CopilotTokenManager(
        githubToken: 'github_pat_ARMED',
        now: () => _baseNow,
      );
      for (var i = 0; i < 5; i++) {
        expect(
          manager.registerStreamEnd(truncationClass: true),
          CopilotTruncationHeal.none,
        );
      }
    });

    test('the heal rides the single-flight exchange (no stampede)', () async {
      var exchangeCalls = 0;
      final client = http_testing.MockClient((request) async {
        exchangeCalls++;
        return http.Response(
          exchangeJson(token: 'cop-healed', expiresAt: 1900000000),
          200,
        );
      });
      final manager = CopilotTokenManager(
        githubToken: 'gh-heal-stampede',
        client: client,
        now: () => _baseNow,
      );

      await manager.get(); // the initial exchange
      expect(
        manager.registerStreamEnd(truncationClass: true),
        CopilotTruncationHeal.none,
      );
      expect(
        manager.registerStreamEnd(truncationClass: true),
        CopilotTruncationHeal.none,
      );
      expect(
        manager.registerStreamEnd(truncationClass: true),
        CopilotTruncationHeal.fire,
      );
      manager.invalidate();

      // Two concurrent streams heal together: ONE exchange, one token —
      // both gets join the same in-flight future.
      final healed = Future.wait(<Future<String>>[
        manager.get(),
        manager.get(),
      ]);
      expect(await healed, everyElement('cop-healed'));
      expect(exchangeCalls, 2); // initial + the single heal exchange
    });
  });

  group('truncation self-heal (#2327)', () {
    // Accept-then-truncate enforcement: the API answers 200 with an SSE
    // that closes before the finish_reason chunk. The wrapper counts
    // CONSECUTIVE truncation-class stream ends per token — across the
    // retry ladder's separate attempts — and heals at 3: invalidate +
    // fresh exchange + one retry on the new token, rate-bounded to one
    // heal cycle per window.
    Future<List<AssistantMessageEvent>> turn(
      FakeCopilotBackend backend,
      String githubToken,
    ) => streamCopilot(
      copilotModel,
      simpleContext(),
      CopilotOptions(githubToken: githubToken),
      backend.client(),
    ).toList();

    test(
      '3 consecutive truncated streams heal: re-exchange + one retry on the fresh token',
      () async {
        var chatCount = 0;
        final backend = FakeCopilotBackend()
          ..chatHandler = (_) async {
            chatCount++;
            return sseResponse(chatCount <= 3 ? truncatingSse() : chatSse());
          };

        // Attempts 1 and 2 are one-off truncations: today's semantics —
        // the raw cut-transport error, no second exchange.
        final first = await turn(backend, 'gh-trunc-heal');
        expect(backend.chatCalls, 1);
        expect(backend.exchangeCalls, 1);
        expect(first.last, isA<ErrorEvent>());
        expect(
          (first.last as ErrorEvent).error.errorMessage,
          contains('stream ended without finish_reason'),
        );

        await turn(backend, 'gh-trunc-heal');
        expect(backend.chatCalls, 2);
        expect(backend.exchangeCalls, 1);

        // The third consecutive end fires the heal: a SECOND exchange,
        // then exactly one retry on the fresh token — served clean here.
        final third = await turn(backend, 'gh-trunc-heal');
        expect(backend.exchangeCalls, 2);
        expect(backend.chatCalls, 4);
        expect(
          hdr(backend.chatRequests.last, 'authorization'),
          contains('cop-2'),
        );
        expect(third.last, isA<DoneEvent>());
        expect(third.whereType<ErrorEvent>(), isEmpty);
      },
    );

    test(
      'healed but still truncating surfaces the class-named terminal',
      () async {
        final backend = FakeCopilotBackend()
          ..chatHandler = (_) async => sseResponse(truncatingSse());

        await turn(backend, 'gh-trunc-terminal');
        await turn(backend, 'gh-trunc-terminal');
        final third = await turn(backend, 'gh-trunc-terminal');

        // The heal fired (second exchange) and the retried attempt ALSO
        // truncated: the user-facing error names the class and the remedy.
        expect(backend.exchangeCalls, 2);
        expect(backend.chatCalls, 4);
        final error = third.whereType<ErrorEvent>().single;
        expect(error.reason, StopReason.error);
        expect(
          error.error.errorMessage,
          contains('copilot stream truncated ×3'),
        );
        expect(error.error.errorMessage, contains('token refreshed'));
        expect(error.error.errorMessage, contains('auth/geo/revocation'));
      },
    );

    test(
      'a clean stream end resets the streak (two more truncations stay one-offs)',
      () async {
        var chatCount = 0;
        final backend = FakeCopilotBackend()
          ..chatHandler = (_) async {
            chatCount++;
            return sseResponse(chatCount == 3 ? chatSse() : truncatingSse());
          };

        await turn(backend, 'gh-trunc-reset'); // truncation 1
        await turn(backend, 'gh-trunc-reset'); // truncation 2
        await turn(backend, 'gh-trunc-reset'); // clean — the streak resets
        await turn(backend, 'gh-trunc-reset'); // truncation 1 again
        final fifth = await turn(backend, 'gh-trunc-reset'); // truncation 2

        expect(backend.exchangeCalls, 1); // never healed
        expect(backend.chatCalls, 5);
        expect(
          (fifth.last as ErrorEvent).error.errorMessage,
          contains('stream ended without finish_reason'),
        );
      },
    );

    test('one heal cycle per window: the cap stops exchange loops', () async {
      final backend = FakeCopilotBackend()
        ..chatHandler = (_) async => sseResponse(truncatingSse());

      for (var i = 0; i < 3; i++) {
        await turn(backend, 'gh-trunc-capped'); // heals inside the 3rd
      }
      expect(backend.exchangeCalls, 2); // initial + the one heal

      // Still inside the heal window: three FURTHER consecutive ends
      // must not churn exchanges (the oversized-context border case).
      for (var i = 0; i < 3; i++) {
        final events = await turn(backend, 'gh-trunc-capped');
        expect(events.whereType<ErrorEvent>(), isNotEmpty);
      }
      expect(backend.exchangeCalls, 2);
    });

    test('PAT mode never heals', () async {
      final backend = FakeCopilotBackend()
        ..chatHandler = (_) async => sseResponse(truncatingSse());

      for (var i = 0; i < 3; i++) {
        final events = await turn(backend, 'github_pat_TRUNC_PAT');
        expect(
          (events.last as ErrorEvent).error.errorMessage,
          contains('stream ended without finish_reason'),
        );
      }
      expect(backend.chatCalls, 3);
      expect(backend.exchangeCalls, 0); // no exchange path exists
    });

    test('the heal recycles the shared provider client once', () async {
      var chatCount = 0;
      final backend = FakeCopilotBackend()
        ..chatHandler = (_) async {
          chatCount++;
          return sseResponse(chatCount <= 3 ? truncatingSse() : chatSse());
        };
      var builds = 0;
      providerHttpClientFactory = () {
        builds++;
        return backend.client();
      };
      addTearDown(() {
        providerHttpClientFactory = null;
        debugResetSharedProviderHttpClient();
      });

      // No injected client: the wrapper rides the SHARED keep-alive
      // client — the only path where the heal recycles the pool.
      Future<List<AssistantMessageEvent>> sharedTurn() => streamCopilot(
        copilotModel,
        simpleContext(),
        CopilotOptions(githubToken: 'gh-trunc-recycle'),
      ).toList();

      final before = sharedProviderHttpClient();
      await sharedTurn(); // truncation 1
      await sharedTurn(); // truncation 2
      await sharedTurn(); // truncation 3 → heal + retry

      expect(backend.exchangeCalls, 2);
      final after = sharedProviderHttpClient();
      expect(builds, 2); // one rebuild — the production recycle
      expect(identical(before, after), isFalse);
    });

    test(
      'a concurrent stream mid-request survives the heal-triggered recycle',
      () async {
        // The recycle must not cut streams that already fetched the shared
        // client (#2327 review r2): the heal swaps the shared reference
        // atomically and never force-closes the OLD pool — stream A below
        // stays mid-request beyond the old implementation's drain grace.
        var builds = 0;
        var chatCalls = 0;
        var exchangeCalls = 0;
        final spies = <_HealSpyClient>[];
        final aInFlight = Completer<void>();
        final aRelease = Completer<void>();
        final mock = http_testing.MockClient.streaming((request, body) async {
          if (request.url.host == 'api.github.com') {
            exchangeCalls++;
            return http.StreamedResponse(
              Stream.value(
                utf8.encode(
                  exchangeJson(
                    token: 'cop-$exchangeCalls',
                    expiresAt: _baseNow.millisecondsSinceEpoch ~/ 1000 + 1800,
                  ),
                ),
              ),
              200,
            );
          }
          chatCalls++;
          if (chatCalls == 1) {
            // Stream A: in-flight on the OLD client across the heal.
            aInFlight.complete();
            await aRelease.future;
            if (spies.first.closed) {
              throw StateError(
                'connection aborted: shared client closed mid-request',
              );
            }
            return sseResponse(chatSse());
          }
          // Streams B1-B3 truncate; the post-heal retry (5) streams clean.
          return sseResponse(chatCalls <= 4 ? truncatingSse() : chatSse());
        });
        providerHttpClientFactory = () {
          builds++;
          final spy = _HealSpyClient(mock);
          spies.add(spy);
          return spy;
        };
        addTearDown(() {
          providerHttpClientFactory = null;
          debugResetSharedProviderHttpClient();
        });

        final before = sharedProviderHttpClient(); // build 1 — stream A's pool
        // Stream A: starts, reaches its in-flight gate, then WAITS.
        final aFuture = streamCopilot(
          copilotModel,
          simpleContext(),
          CopilotOptions(githubToken: 'gh-heal-concurrent'),
        ).toList();
        await aInFlight.future;

        // B1-B3: three consecutive truncations; the third fires the heal.
        await streamCopilot(
          copilotModel,
          simpleContext(),
          CopilotOptions(githubToken: 'gh-heal-concurrent'),
        ).toList();
        await streamCopilot(
          copilotModel,
          simpleContext(),
          CopilotOptions(githubToken: 'gh-heal-concurrent'),
        ).toList();
        await streamCopilot(
          copilotModel,
          simpleContext(),
          CopilotOptions(githubToken: 'gh-heal-concurrent'),
        ).toList(); // B3 → its third consecutive end fires the heal

        // The heal swapped the pool for the healed retry (AC4 observable):
        // a fresh client exists and A's pool is NOT force-closed yet —
        // A is still draining on it.
        expect(builds, 2);
        expect(identical(before, sharedProviderHttpClient()), isFalse);
        expect(spies.first.closed, isFalse);

        // Outlast the old implementation's grace while A is STILL
        // in-flight. A timer is not drain awareness: closing here would
        // abort A exactly like the original eager-close implementation.
        await Future<void>.delayed(const Duration(milliseconds: 120));
        final closedWhileInFlight = spies.first.closed;
        aRelease.complete();
        final a = await aFuture;
        expect(closedWhileInFlight, isFalse);
        expect(a.last, isA<DoneEvent>());
        expect(a.whereType<ErrorEvent>(), isEmpty);
        expect(spies.first.closed, isFalse);
        expect(spies[1].closed, isFalse); // the live pool stays untouched
      },
    );

    test('tolerated silent truncations count toward the heal too', () async {
      var chatCount = 0;
      final backend = FakeCopilotBackend()
        ..chatHandler = (_) async {
          chatCount++;
          return sseResponse(
            chatCount <= 3 ? silentlyTruncatedSse() : chatSse(),
          );
        };

      // The flagged shape (deltas streamed, no finish_reason) is NOT an
      // error event — but the ends still count: the first two come back
      // flagged, the third fires the heal and its retry streams clean.
      for (var i = 0; i < 2; i++) {
        final events = await turn(backend, 'gh-trunc-flagged');
        final done = events.last as DoneEvent;
        expect(done.reason, StopReason.stop);
        expect(
          done.message.errorMessage,
          contains('stream ended without finish_reason'),
        );
      }
      final third = await turn(backend, 'gh-trunc-flagged');
      expect(backend.exchangeCalls, 2);
      expect(backend.chatCalls, 4); // 3 flagged ends + the healed retry
      expect(third.last, isA<DoneEvent>());
      expect((third.last as DoneEvent).message.errorMessage, isNull);
    });

    test(
      'geo-restricted exchange surfaces the loud card once per episode',
      () async {
        final cards = <String>[];
        copilotProviderCardNotice = cards.add;
        addTearDown(() => copilotProviderCardNotice = null);
        final backend = FakeCopilotBackend(
          exchangeStatus: 403,
          exchangeBody:
              '{"message":"At this time, Copilot is not available in your '
              'location. You are currently logged in as example_epam.",'
              '"notification_id":"trade_restricted_country"}',
        )..chatHandler = (_) async => sseResponse(chatSse());

        final events = await turn(backend, 'gh-geo-card');
        expect(events.whereType<ErrorEvent>(), isNotEmpty); // chain proceeds
        expect(cards, hasLength(1));
        expect(cards.single, contains('blocked by location'));
        expect(cards.single, contains('VPN'));

        // Still geo-blocked (no cached token — every get re-exchanges): the
        // card fires once per EPISODE, not once per attempt.
        await turn(backend, 'gh-geo-card');
        expect(cards, hasLength(1));
      },
    );

    test('a plain 403 exchange never cards', () async {
      final cards = <String>[];
      copilotProviderCardNotice = cards.add;
      addTearDown(() => copilotProviderCardNotice = null);
      final backend = FakeCopilotBackend(exchangeStatus: 403);

      final events = await turn(backend, 'gh-plain-403');
      expect(cards, isEmpty);
      expect(events.whereType<ErrorEvent>(), isNotEmpty);
    });
  });

  group('streamCopilot', () {
    test('streams chat completions over the exchanged copilot token', () async {
      final backend = FakeCopilotBackend()
        ..chatHandler = (_) async => sseResponse(chatSse());

      final events = await streamCopilot(
        copilotModel,
        simpleContext(),
        CopilotOptions(githubToken: 'gh-happy'),
        backend.client(),
      ).toList();

      expect(backend.exchangeCalls, 1);
      expect(backend.chatCalls, 1);
      final request = backend.chatRequests.single;
      expect(
        request.url,
        Uri.parse('https://api.githubcopilot.com/chat/completions'),
      );
      expect(hdr(request, 'authorization'), 'Bearer cop-1');
      expect(hdr(request, 'copilot-integration-id'), 'vscode-chat');
      expect(hdr(request, 'openai-intent'), 'conversation-agent');
      expect(hdr(request, 'x-github-api-version'), '2025-10-01');
      expect(hdr(request, 'x-request-id'), isNotEmpty);
      expect(hdr(request, 'x-initiator'), 'user'); // last message is user
      expect(hdr(request, 'copilot-vision-request'), isNull); // no images

      final deltas = events.whereType<TextDeltaEvent>().toList();
      expect(deltas.map((d) => d.delta).join(), 'Hel lo');
      final done = events.last as DoneEvent;
      expect(done.reason, StopReason.stop);
    });

    test(
      'sends X-Initiator: agent when the last message is the assistant',
      () async {
        final backend = FakeCopilotBackend()
          ..chatHandler = (_) async => sseResponse(chatSse());

        await streamCopilot(
          copilotModel,
          Context(
            messages: [
              UserMessage.text('hi', timestamp: DateTime.utc(2026)),
              _assistantTurn(),
            ],
          ),
          CopilotOptions(githubToken: 'gh-agent'),
          backend.client(),
        ).toList();

        expect(hdr(backend.chatRequests.single, 'x-initiator'), 'agent');
      },
    );

    test(
      'sends Copilot-Vision-Request: true only when images ride along',
      () async {
        Future<String?> visionHeader(Model model, Context context) async {
          final backend = FakeCopilotBackend()
            ..chatHandler = (_) async => sseResponse(chatSse());
          await streamCopilot(
            model,
            context,
            CopilotOptions(githubToken: 'gh-vision'),
            backend.client(),
          ).toList();
          return hdr(backend.chatRequests.single, 'copilot-vision-request');
        }

        expect(await visionHeader(copilotModel, imageContext()), 'true');
        expect(await visionHeader(copilotModel, simpleContext()), isNull);
        // Images in the transcript but a text-only model: the adapter
        // downgrades them, so the request carries none.
        expect(await visionHeader(textOnlyModel(), imageContext()), isNull);
      },
    );

    test(
      'a 401 refreshes the copilot token and retries exactly once',
      () async {
        final backend = FakeCopilotBackend();
        backend.chatHandler = (_) async => backend.chatCalls == 1
            ? emptyResponse(401)
            : sseResponse(chatSse(text: 'recovered'));

        final events = await streamCopilot(
          copilotModel,
          simpleContext(),
          CopilotOptions(
            githubToken: 'gh-401',
            tokenManager: _manager(backend),
          ),
          backend.client(),
        ).toList();

        expect(backend.exchangeCalls, 2); // initial + refresh after 401
        expect(backend.chatCalls, 2);
        expect(hdr(backend.chatRequests.last, 'authorization'), 'Bearer cop-2');
        expect(
          events.whereType<TextDeltaEvent>().map((d) => d.delta).join(),
          'recovered',
        );
        expect(events.last, isA<DoneEvent>());
      },
    );

    test('a second consecutive 401 is surfaced, not retried again', () async {
      final backend = FakeCopilotBackend();
      backend.chatHandler = (_) async => emptyResponse(401);

      final events = await streamCopilot(
        copilotModel,
        simpleContext(),
        CopilotOptions(githubToken: 'gh-401-twice'),
        backend.client(),
      ).toList();

      expect(backend.chatCalls, 2); // initial + exactly one retry
      final error = events.whereType<ErrorEvent>().single;
      expect(error.reason, StopReason.error);
    });

    test('a non-auth error surfaces without a retry', () async {
      final backend = FakeCopilotBackend();
      backend.chatHandler = (_) async => http.StreamedResponse(
        Stream.value(utf8.encode('server exploded')),
        500,
      );

      final events = await streamCopilot(
        copilotModel,
        simpleContext(),
        CopilotOptions(githubToken: 'gh-500'),
        backend.client(),
      ).toList();

      expect(backend.chatCalls, 1);
      expect(backend.exchangeCalls, 1);
      expect(events.whereType<ErrorEvent>(), hasLength(1));
    });

    test('a dead GitHub token becomes an error event naming re-auth', () async {
      final backend = FakeCopilotBackend()..exchangeStatus = 401;

      final events = await streamCopilot(
        copilotModel,
        simpleContext(),
        CopilotOptions(githubToken: 'gh-dead'),
        backend.client(),
      ).toList();

      expect(backend.chatCalls, 0);
      final error = events.whereType<ErrorEvent>().single;
      expect(error.reason, StopReason.error);
      expect(error.error.errorMessage, contains('/provider copilot'));
    });

    test(
      'no injected client: the shared keep-alive client carries the stream',
      () async {
        // Every other stream test injects a client, so the
        // `client ?? sharedProviderHttpClient()` fallback line never ran
        // (CRAP ratchet: the CC-12 wrapper at 97.1% line coverage reads
        // 12.0035 > 12.0). The shared client is stubbed through the
        // [providerHttpClientFactory] seam — no real network.
        final backend = FakeCopilotBackend()
          ..chatHandler = (_) async => sseResponse(chatSse());
        final savedFactory = providerHttpClientFactory;
        debugResetSharedProviderHttpClient();
        providerHttpClientFactory = () => backend.client();
        addTearDown(() {
          providerHttpClientFactory = savedFactory;
          debugResetSharedProviderHttpClient();
        });

        // PAT mode: the token manager answers from the token itself, so the
        // only HTTP traffic in this test is the chat POST — proof it rode
        // the shared client (the factory product).
        final events = await streamCopilot(
          copilotModel,
          simpleContext(),
          CopilotOptions(githubToken: 'github_pat_SHARED'),
        ).toList();

        expect(backend.chatCalls, 1);
        expect(backend.exchangeCalls, 0);
        final deltas = events.whereType<TextDeltaEvent>().toList();
        expect(deltas.map((d) => d.delta).join(), 'Hel lo');
        expect((events.last as DoneEvent).reason, StopReason.stop);
      },
    );
  });

  group('copilot /models dialect', () {
    http.Client modelsClient(
      FakeCopilotBackend backend,
      void Function(http.BaseRequest) onModels,
      String modelsBody,
    ) => http_testing.MockClient((request) async {
      if (request.url.host == 'api.github.com') {
        backend.exchangeCalls++;
        return http.Response(
          exchangeJson(
            token: backend.tokenFactory?.call(1) ?? 'cop-1',
            expiresAt: 1900000000,
          ),
          200,
        );
      }
      onModels(request);
      return http.Response(modelsBody, 200);
    });

    test('exchanges then GETs /models with the copilot token', () async {
      final backend = FakeCopilotBackend();
      http.BaseRequest? modelsRequest;
      final client = modelsClient(
        backend,
        (request) => modelsRequest = request,
        jsonEncode({
          'data': [
            {
              'id': 'gpt-4.1',
              'model_picker_enabled': true,
              'capabilities': {
                'limits': {
                  'max_context_window_tokens': 1000000,
                  'max_output_tokens': 32768,
                },
              },
              'supported_endpoints': ['/chat/completions'],
            },
            {
              'id': 'claude-sonnet-4',
              'model_picker_enabled': true,
              'capabilities': {
                'limits': {
                  'max_context_window_tokens': 200000,
                  'max_output_tokens': 8192,
                },
              },
            },
            {'id': 'no-limits-model', 'model_picker_enabled': true},
          ],
        }),
      );

      final (ids, windows, caps, _) = await fetchModelsForEndpoint(
        'https://api.githubcopilot.com',
        apiKey: 'gh-1',
        provider: 'copilot',
        client: client,
      );

      expect(backend.exchangeCalls, 1);
      expect(
        modelsRequest!.url,
        Uri.parse('https://api.githubcopilot.com/models'),
      );
      expect(hdr(modelsRequest!, 'authorization'), 'Bearer cop-1');
      expect(ids, ['claude-sonnet-4', 'gpt-4.1', 'no-limits-model']);
      expect(windows['gpt-4.1'], 1000000);
      expect(windows['claude-sonnet-4'], 200000);
      expect(caps['gpt-4.1'], 32768);
    });

    test('matches githubcopilot hosts without a provider hint', () async {
      final backend = FakeCopilotBackend();
      var sawModels = false;
      final client = modelsClient(
        backend,
        (_) => sawModels = true,
        jsonEncode({'data': []}),
      );

      final (ids, _, _, _) = await fetchModelsForEndpoint(
        'https://api.business.githubcopilot.com',
        apiKey: 'gh-1',
        client: client,
      );

      expect(sawModels, isTrue);
      expect(ids, isEmpty);
    });

    test('any failure answers empty info', () async {
      final client = http_testing.MockClient(
        (_) async => http.Response('{"message": "Bad credentials"}', 401),
      );

      final (ids, windows, caps, _) = await fetchModelsForEndpoint(
        'https://api.githubcopilot.com',
        apiKey: 'gh-1',
        provider: 'copilot',
        client: client,
      );

      expect(ids, isEmpty);
      expect(windows, isEmpty);
      expect(caps, isEmpty);
    });
  });

  group('copilot catalog entry', () {
    tearDown(() => providerFilterEnvOverride = null);

    test('the spec carries the Copilot defaults', () {
      final spec = catalogProvider('copilot');
      expect(spec, isNotNull);
      expect(spec!.kind, 'copilot');
      expect(spec.api, 'openai-completions');
      expect(spec.defaultBaseUrl, 'https://api.githubcopilot.com');
      expect(spec.apiKeyEnvNames, ['COPILOT_GITHUB_TOKEN']);
      expect(spec.contextWindow, 1000000);
      expect(spec.maxTokens, 32768);
      expect(spec.visible, isTrue);
    });

    test('the kind builds a copilot stream function', () {
      expect(() => providerStreamFunction('copilot', 'gh-1'), returnsNormally);
    });

    test('buildCliDefaultModel requires an explicit model id', () {
      final model = buildCliDefaultModel('copilot', modelId: 'gpt-4.1');
      expect(model.id, 'gpt-4.1');
      expect(model.baseUrl, 'https://api.githubcopilot.com');
    });

    test('copilot is a legal custom-provider api type and cli kind', () {
      expect(customProviderApiTypes, contains('copilot'));
      expect(cliProviderKinds, contains('copilot'));
    });

    test('the FA_PROVIDERS filter honors copilot', () {
      providerFilterEnvOverride = 'copilot';
      expect(enabledProviderNames(), ['copilot']);
      expect(catalogProvider('copilot'), isNotNull);
      providerFilterEnvOverride = 'dial';
      expect(catalogProvider('copilot'), isNull);
    });
  });

  group('copilotApiBaseUrlFromToken', () {
    test('parses proxy-ep into the tenant API host', () {
      expect(
        copilotApiBaseUrlFromToken(
          'tid=abc;exp=1900000000;proxy-ep=proxy.tenant-x.githubcopilot.com;sku=enterprise',
        ),
        'https://api.tenant-x.githubcopilot.com',
      );
      expect(
        copilotApiBaseUrlFromToken('proxy-ep=proxy.business.githubcopilot.com'),
        'https://api.business.githubcopilot.com',
      );
    });

    test('returns null without a proxy-ep field', () {
      expect(copilotApiBaseUrlFromToken('cop-1'), isNull);
      expect(copilotApiBaseUrlFromToken(''), isNull);
    });
  });

  group('PAT mode (fine-grained github_pat_…)', () {
    test('streams chat completions with the raw PAT and the developer-cli '
        'identity — no token exchange', () async {
      installCopilotCliIdentity(version: '1.2.3', os: 'linux');
      final backend = FakeCopilotBackend()
        ..chatHandler = (_) async => sseResponse(chatSse());

      final events = await streamCopilot(
        copilotModel,
        simpleContext(),
        CopilotOptions(githubToken: 'github_pat_PATMODE1'),
        backend.client(),
      ).toList();

      // The exchange is never called: the PAT is the bearer itself and
      // the request goes straight to the configured base URL (a PAT has
      // no proxy-ep to learn a tenant host from).
      expect(backend.exchangeCalls, 0);
      expect(backend.chatCalls, 1);
      final request = backend.chatRequests.single;
      expect(
        request.url,
        Uri.parse('https://api.githubcopilot.com/chat/completions'),
      );
      expect(hdr(request, 'authorization'), 'Bearer github_pat_PATMODE1');
      expect(hdr(request, 'copilot-integration-id'), 'copilot-developer-cli');
      expect(hdr(request, 'user-agent'), 'copilot/1.2.3 (linux) term/unknown');
      expect(hdr(request, 'x-request-id'), isNotEmpty);
      expect(hdr(request, 'x-initiator'), 'user');
      final deltas = events.whereType<TextDeltaEvent>().toList();
      expect(deltas.map((d) => d.delta).join(), 'Hel lo');
      expect(events.last, isA<DoneEvent>());
    });

    test('an exchanged OAuth token keeps the vscode-chat identity', () async {
      final backend = FakeCopilotBackend()
        ..chatHandler = (_) async => sseResponse(chatSse());

      await streamCopilot(
        copilotModel,
        simpleContext(),
        CopilotOptions(githubToken: 'gh-oauth-identity'),
        backend.client(),
      ).toList();

      final request = backend.chatRequests.single;
      expect(backend.exchangeCalls, 1);
      expect(hdr(request, 'authorization'), 'Bearer cop-1');
      expect(hdr(request, 'copilot-integration-id'), 'vscode-chat');
      expect(hdr(request, 'user-agent'), 'GitHubCopilotChat/0.37.6');
    });

    test(
      'a 401 in PAT mode surfaces the error without a refresh retry',
      () async {
        final backend = FakeCopilotBackend();
        backend.chatHandler = (_) async => emptyResponse(401);

        final events = await streamCopilot(
          copilotModel,
          simpleContext(),
          CopilotOptions(githubToken: 'github_pat_DEADPAT'),
          backend.client(),
        ).toList();

        // Nothing to refresh — the PAT IS the credential: one request, no
        // exchange, no retry, then the error.
        expect(backend.chatCalls, 1);
        expect(backend.exchangeCalls, 0);
        expect(events.whereType<ErrorEvent>(), hasLength(1));
        expect(events.last, isA<ErrorEvent>());
      },
    );

    test('the token manager answers PATs directly, never exchanging', () async {
      final backend = FakeCopilotBackend()
        ..chatHandler = (_) async => sseResponse('');
      final manager = CopilotTokenManager(
        githubToken: 'github_pat_TOKMGR',
        client: backend.client(),
      );

      expect(await manager.get(), 'github_pat_TOKMGR');
      expect(await manager.get(), 'github_pat_TOKMGR');
      expect(backend.exchangeCalls, 0);
    });

    test('the /models dialect uses the PAT directly against the configured '
        'base URL', () async {
      http.BaseRequest? modelsRequest;
      final client = http_testing.MockClient((request) async {
        if (request.url.host == 'api.github.com') {
          throw StateError('PAT mode must never call the token exchange');
        }
        modelsRequest = request;
        return http.Response(
          jsonEncode({
            'data': [
              {
                'id': 'gpt-4.1',
                'model_picker_enabled': true,
                'capabilities': {
                  'limits': {
                    'max_context_window_tokens': 1000000,
                    'max_output_tokens': 32768,
                  },
                },
              },
            ],
          }),
          200,
        );
      });

      final (ids, windows, caps, _) = await fetchModelsForEndpoint(
        'https://api.business.githubcopilot.com',
        apiKey: 'github_pat_MODELS1',
        provider: 'copilot',
        client: client,
      );

      expect(ids, ['gpt-4.1']);
      expect(windows['gpt-4.1'], 1000000);
      expect(caps['gpt-4.1'], 32768);
      expect(
        modelsRequest!.url,
        Uri.parse('https://api.business.githubcopilot.com/models'),
      );
      expect(hdr(modelsRequest!, 'authorization'), 'Bearer github_pat_MODELS1');
      expect(
        hdr(modelsRequest!, 'copilot-integration-id'),
        'copilot-developer-cli',
      );
      expect(hdr(modelsRequest!, 'user-agent'), contains('copilot/'));
    });

    test('copilotPatApiHeaders carries the first-party CLI identity', () {
      installCopilotCliIdentity(version: '9.9.9', os: 'macos');
      final headers = copilotPatApiHeaders(pat: 'github_pat_H');

      expect(headers['authorization'], 'Bearer github_pat_H');
      expect(headers['content-type'], 'application/json');
      expect(headers['copilot-integration-id'], 'copilot-developer-cli');
      expect(headers['user-agent'], 'copilot/9.9.9 (macos) term/unknown');
      expect(headers['x-request-id'], isNotEmpty);
    });

    test('copilotRequestHeaders dispatches by token shape', () {
      final pat = copilotRequestHeaders(copilotToken: 'github_pat_X');
      expect(pat['copilot-integration-id'], 'copilot-developer-cli');
      final oauth = copilotRequestHeaders(copilotToken: 'cop-1');
      expect(oauth['copilot-integration-id'], 'vscode-chat');
    });

    test(
      'a PAT 404 on the exchange names the fa PAT mode and the CLI',
      () async {
        final client = http_testing.MockClient(
          (_) async =>
              http.Response('{"message":"Not Found","status":"404"}', 404),
        );

        await expectLater(
          fetchCopilotApiToken(githubToken: 'github_pat_OLD', client: client),
          throwsA(
            isA<CopilotAuthException>().having(
              (e) => e.message,
              'message',
              allOf(contains('404'), contains('fine-grained PAT')),
            ),
          ),
        );
      },
    );
  });

  group('token-derived tenant host (proxy-ep)', () {
    test('the chat POST follows the token proxy-ep host', () async {
      final backend = FakeCopilotBackend(
        chatHandler: (request) async => sseResponse(chatSse() + _doneChunk),
      );
      backend.tokenFactory = (n) =>
          'tid=t;exp=1900000000;proxy-ep=proxy.tenant-x.githubcopilot.com';

      final message = await streamCopilot(
        copilotModel,
        simpleContext(),
        const CopilotOptions(githubToken: 'gh-tenant-x'),
        backend.client(),
      ).result;

      expect(message.stopReason, StopReason.stop);
      expect(backend.chatRequests, hasLength(1));
      expect(
        backend.chatRequests.single.url,
        Uri.parse('https://api.tenant-x.githubcopilot.com/chat/completions'),
        reason: 'the token names the tenant host, not the tier picker',
      );
    });

    test('a proxy-ep-less token keeps the configured base URL', () async {
      final backend = FakeCopilotBackend(
        chatHandler: (request) async => sseResponse(chatSse() + _doneChunk),
      );

      final message = await streamCopilot(
        copilotModel,
        simpleContext(),
        const CopilotOptions(githubToken: 'gh-plain'),
        backend.client(),
      ).result;

      expect(message.stopReason, StopReason.stop);
      expect(backend.chatRequests.single.url.host, 'api.githubcopilot.com');
    });

    test('/models follows the token proxy-ep host', () async {
      http.BaseRequest? modelsRequest;
      final client = http_testing.MockClient((request) async {
        if (request.url.host == 'api.github.com') {
          return http.Response(
            exchangeJson(
              token: 'proxy-ep=proxy.tenant-y.githubcopilot.com;exp=1900000000',
              expiresAt: 1900000000,
            ),
            200,
          );
        }
        modelsRequest = request;
        return http.Response(
          jsonEncode({
            'data': [
              {
                'id': 'gpt-4.1',
                'model_picker_enabled': true,
                'capabilities': {
                  'limits': {
                    'max_context_window_tokens': 1000000,
                    'max_output_tokens': 32768,
                  },
                },
              },
            ],
          }),
          200,
        );
      });

      final (ids, _, _, _) = await fetchModelsForEndpoint(
        'https://api.enterprise.githubcopilot.com',
        apiKey: 'gh-1',
        provider: 'copilot',
        client: client,
      );

      expect(ids, ['gpt-4.1']);
      expect(
        modelsRequest!.url,
        Uri.parse('https://api.tenant-y.githubcopilot.com/models'),
        reason: 'the configured enterprise tier host is only the fallback',
      );
    });
  });

  group('endpoints.api host routing (gh-2600)', () {
    const businessHost = 'https://api.business.githubcopilot.com';
    const enterpriseHost = 'https://api.enterprise.githubcopilot.com';

    Model entryAt(String baseUrl) => Model(
      id: 'gpt-4.1',
      api: 'openai-completions',
      provider: 'copilot',
      baseUrl: baseUrl,
      input: const ['text'],
      contextWindow: 1000000,
      maxTokens: 32768,
    );

    Map<String, dynamic> payload({Object? api}) => {
      'token': 'cop-1',
      'expires_at': 1900000000,
      'refresh_in': 1500,
      if (api != null) 'endpoints': {'api': api},
    };

    group('copilotEndpointsApiFromPayload', () {
      test('a valid Copilot host parses to the normalized URL', () {
        expect(
          copilotEndpointsApiFromPayload(payload(api: '$businessHost/')),
          businessHost,
        );
        expect(
          copilotEndpointsApiFromPayload(payload(api: enterpriseHost)),
          enterpriseHost,
        );
      });

      test('an absent field parses to null (fallback: saved baseUrl)', () {
        expect(copilotEndpointsApiFromPayload(payload()), isNull);
        expect(
          copilotEndpointsApiFromPayload(payload(api: null)),
          isNull,
          reason: 'AC3: no endpoints.api → today’s behavior',
        );
      });

      test('a malformed field parses to null', () {
        expect(
          copilotEndpointsApiFromPayload(payload(api: 42)),
          isNull,
          reason: 'api must be a String',
        );
        expect(
          copilotEndpointsApiFromPayload(payload(api: 'not a url')),
          isNull,
        );
        expect(
          copilotEndpointsApiFromPayload(payload(api: 'api.business')),
          isNull,
          reason: 'no scheme/host',
        );
        expect(copilotEndpointsApiFromPayload({'endpoints': 'nope'}), isNull);
      });

      test('a non-Copilot host is treated as absent AND warns (AC7)', () {
        final warnings = <String>[];
        copilotProviderCardNotice = warnings.add;
        addTearDown(() => copilotProviderCardNotice = null);

        expect(
          copilotEndpointsApiFromPayload(
            payload(api: 'https://evil.example.com/api'),
          ),
          isNull,
          reason: 'never route a credential to an unknown host',
        );
        expect(warnings, hasLength(1));
        expect(warnings.single, contains('evil.example.com'));
        expect(warnings.single, contains('githubcopilot.com'));
      });
      test('a lookalike host is treated as absent AND warns (AC7, dot '
          'boundary)', () {
        final warnings = <String>[];
        copilotProviderCardNotice = warnings.add;
        addTearDown(() => copilotProviderCardNotice = null);

        const lookalikes = [
          'https://evil-githubcopilot.com',
          'https://notgithubcopilot.com/v1',
          'https://fakegithubcopilot.com',
        ];
        for (final lookalike in lookalikes) {
          expect(
            copilotEndpointsApiFromPayload(payload(api: lookalike)),
            isNull,
            reason:
                '$lookalike is not a *.githubcopilot.com host — never '
                'route a credential there',
          );
        }
        expect(warnings, hasLength(lookalikes.length));
        expect(warnings.first, contains('evil-githubcopilot.com'));
      });

      test(
        'fetchCopilotApiToken carries the parsed host on the token',
        () async {
          final client = http_testing.MockClient(
            (_) async => http.Response(
              exchangeJson(
                token: 'cop-1',
                expiresAt: 1900000000,
                endpointsApi: businessHost,
              ),
              200,
            ),
          );

          final token = await fetchCopilotApiToken(
            githubToken: 'gh-endpoints',
            client: client,
          );
          expect(token.endpointsApi, businessHost);
        },
      );
    });

    group('routeCopilotHost', () {
      test('business account + enterprise entry routes with a note (AC1)', () {
        final route = routeCopilotHost(
          endpointsApi: businessHost,
          entryBaseUrl: enterpriseHost,
        );
        expect(route.targetBaseUrl, businessHost);
        expect(route.accountHost, isNull, reason: 'routing is possible');
        expect(route.note, isNotNull);
        expect(route.note, contains(businessHost));
        expect(route.note, contains(enterpriseHost));
      });

      test('enterprise account + business entry routes too (AC2)', () {
        final route = routeCopilotHost(
          endpointsApi: enterpriseHost,
          entryBaseUrl: businessHost,
        );
        expect(route.targetBaseUrl, enterpriseHost);
        expect(route.note, isNotNull);
      });

      test('equal hosts proceed without a note', () {
        final route = routeCopilotHost(
          endpointsApi: businessHost,
          entryBaseUrl: businessHost,
        );
        expect(route.targetBaseUrl, businessHost);
        expect(route.note, isNull);
      });

      test('absent endpoints.api keeps the entry baseUrl (AC3)', () {
        final route = routeCopilotHost(
          endpointsApi: null,
          entryBaseUrl: enterpriseHost,
        );
        expect(route.targetBaseUrl, enterpriseHost);
        expect(route.note, isNull);
        expect(route.accountHost, isNull);
      });

      test('a custom proxy entry is pinned, mismatch reported instead', () {
        const proxy = 'https://copilot-proxy.corp.example/v1';
        final route = routeCopilotHost(
          endpointsApi: businessHost,
          entryBaseUrl: proxy,
        );
        expect(route.targetBaseUrl, proxy, reason: 'never reroute a proxy');
        expect(route.note, isNull);
        expect(route.accountHost, businessHost);
      });

      test('trailing-slash entry host counts as equal', () {
        final route = routeCopilotHost(
          endpointsApi: businessHost,
          entryBaseUrl: '$businessHost/',
        );
        expect(route.note, isNull);
        expect(route.accountHost, isNull);
      });

      test('a lookalike entry host is NOT a Copilot tier host (dot '
          'boundary)', () {
        const lookalike = 'https://evil-githubcopilot.com/v1';
        final route = routeCopilotHost(
          endpointsApi: businessHost,
          entryBaseUrl: lookalike,
        );
        expect(
          route.targetBaseUrl,
          lookalike,
          reason:
              'a lookalike registrable domain is the explicit user '
              'target — never rerouted',
        );
        expect(
          route.accountHost,
          businessHost,
          reason: 'the mismatch stays pinnable for the named terminal',
        );
        expect(route.note, isNull);
      });

      test('the note and the mismatch never carry token material (E7)', () {
        final route = routeCopilotHost(
          endpointsApi: businessHost,
          entryBaseUrl: enterpriseHost,
        );
        final text = '${route.note ?? ''} ${route.accountHost ?? ''}';
        expect(text.contains('cop-'), isFalse);
        expect(text.contains('ghu_'), isFalse);
      });

      test('copilotAccountTypeForHost names the plan', () {
        expect(copilotAccountTypeForHost(businessHost), 'business');
        expect(copilotAccountTypeForHost(enterpriseHost), 'enterprise');
        expect(
          copilotAccountTypeForHost('https://api.githubcopilot.com'),
          'individual',
        );
      });

      test('/models follows the endpoints.api host too (E5)', () async {
        http.BaseRequest? modelsRequest;
        final client = http_testing.MockClient((request) async {
          if (request.url.host == 'api.github.com') {
            return http.Response(
              exchangeJson(
                token: 'cop-models',
                expiresAt: 1900000000,
                endpointsApi: businessHost,
              ),
              200,
            );
          }
          modelsRequest = request;
          return http.Response(
            jsonEncode({
              'data': [
                {
                  'id': 'gpt-4.1',
                  'model_picker_enabled': true,
                  'capabilities': {
                    'limits': {
                      'max_context_window_tokens': 1000000,
                      'max_output_tokens': 32768,
                    },
                  },
                },
              ],
            }),
            200,
          );
        });

        final (ids, _, _, _) = await fetchModelsForEndpoint(
          enterpriseHost,
          apiKey: 'ghu-models',
          provider: 'copilot',
          client: client,
        );

        expect(ids, ['gpt-4.1']);
        expect(
          modelsRequest!.url,
          Uri.parse('$businessHost/models'),
          reason: 'the exchange named the account host (gh-2600)',
        );
      });

      test(
        '/models keeps a custom-proxy configuredBase (E5 × AC4 parity)',
        () async {
          http.BaseRequest? modelsRequest;
          final client = http_testing.MockClient((request) async {
            if (request.url.host == 'api.github.com') {
              return http.Response(
                exchangeJson(
                  token: '[REDACTED:Sensitive-Value]',
                  expiresAt: 1900000000,
                  endpointsApi: businessHost,
                ),
                200,
              );
            }
            modelsRequest = request;
            return http.Response(
              jsonEncode({
                'data': [
                  {
                    'id': 'gpt-4.1',
                    'model_picker_enabled': true,
                    'capabilities': {
                      'limits': {
                        'max_context_window_tokens': 1000000,
                        'max_output_tokens': 32768,
                      },
                    },
                  },
                ],
              }),
              200,
            );
          });

          const proxy = 'https://copilot-proxy.corp.example/v1';
          await fetchModelsForEndpoint(
            proxy,
            apiKey: '[REDACTED:Sensitive-Value]',
            provider: 'copilot',
            client: client,
          );

          expect(
            modelsRequest!.url,
            Uri.parse('$proxy/models'),
            reason:
                'a custom proxy baseUrl is the explicit user target — the '
                'account host must not bypass it (AC4), same as chat (E5)',
          );
        },
      );

      test('the mismatch marker is detectable for the CLI suppression', () {
        expect(isCopilotHostMismatchMessage('something else'), isFalse);
        expect(
          isCopilotHostMismatchMessage(
            'Copilot account host mismatch (HTTP 401): the key is valid — '
            'this account is served by $businessHost but the entry points '
            'at https://copilot-proxy.corp.example/v1 — fix: /provider '
            'copilot → business, or edit the entry baseUrl.',
          ),
          isTrue,
        );
      });
    });

    group('streamCopilot host routing', () {
      test(
        'routes a business-account token away from the enterprise entry (AC1)',
        () async {
          final cards = <String>[];
          copilotProviderCardNotice = cards.add;
          addTearDown(() => copilotProviderCardNotice = null);
          final backend = FakeCopilotBackend(endpointsApi: businessHost)
            ..chatHandler = (_) async => sseResponse(chatSse() + _doneChunk);

          final message = await streamCopilot(
            entryAt(enterpriseHost),
            simpleContext(),
            const CopilotOptions(githubToken: 'gh-route-b'),
            backend.client(),
          ).result;

          expect(message.stopReason, StopReason.stop);
          expect(backend.exchangeCalls, 1);
          expect(
            backend.chatRequests.single.url,
            Uri.parse('$businessHost/chat/completions'),
            reason: 'the exchange named the account host',
          );
          expect(
            hdr(backend.chatRequests.single, 'authorization'),
            'Bearer cop-1',
          );
          expect(cards, hasLength(1));
          expect(cards.single, contains(businessHost));
          expect(cards.single, contains(enterpriseHost));
        },
      );

      test('routes the mirrored direction (AC2)', () async {
        final backend = FakeCopilotBackend(endpointsApi: enterpriseHost)
          ..chatHandler = (_) async => sseResponse(chatSse() + _doneChunk);

        await streamCopilot(
          entryAt(businessHost),
          simpleContext(),
          const CopilotOptions(githubToken: 'gh-route-e'),
          backend.client(),
        ).toList();

        expect(
          backend.chatRequests.single.url,
          Uri.parse('$enterpriseHost/chat/completions'),
        );
      });

      test('absent endpoints.api keeps the entry host (AC3)', () async {
        final backend = FakeCopilotBackend()
          ..chatHandler = (_) async => sseResponse(chatSse() + _doneChunk);

        await streamCopilot(
          entryAt(enterpriseHost),
          simpleContext(),
          const CopilotOptions(githubToken: 'gh-route-absent'),
          backend.client(),
        ).toList();

        expect(
          backend.chatRequests.single.url,
          Uri.parse('$enterpriseHost/chat/completions'),
        );
      });

      test(
        'the correction note prints once per token, not per request',
        () async {
          final cards = <String>[];
          copilotProviderCardNotice = cards.add;
          addTearDown(() => copilotProviderCardNotice = null);
          final backend = FakeCopilotBackend(endpointsApi: businessHost)
            ..chatHandler = (_) async => sseResponse(chatSse() + _doneChunk);
          final manager = CopilotTokenManager(
            githubToken: 'gh-note-once',
            client: backend.client(),
          );

          await streamCopilot(
            entryAt(enterpriseHost),
            simpleContext(),
            CopilotOptions(githubToken: 'gh-note-once', tokenManager: manager),
            backend.client(),
          ).toList();
          await streamCopilot(
            entryAt(enterpriseHost),
            simpleContext(),
            CopilotOptions(githubToken: 'gh-note-once', tokenManager: manager),
            backend.client(),
          ).toList();

          expect(backend.chatRequests, hasLength(2));
          expect(cards, hasLength(1), reason: 'one note per token lifetime');
        },
      );

      test(
        'an unwired notice sink never burns the note gate for the token',
        () async {
          final backend = FakeCopilotBackend(endpointsApi: businessHost)
            ..chatHandler = (_) async => sseResponse(chatSse() + _doneChunk);
          final manager = CopilotTokenManager(
            githubToken: 'gh-gate-unwired',
            client: backend.client(),
          );

          // First routed request in a context WITHOUT the card wiring
          // (SDK consumers, Flutter app): the gate must stay intact.
          await streamCopilot(
            entryAt(enterpriseHost),
            simpleContext(),
            CopilotOptions(
              githubToken: 'gh-gate-unwired',
              tokenManager: manager,
            ),
            backend.client(),
          ).toList();

          final cards = <String>[];
          copilotProviderCardNotice = cards.add;
          addTearDown(() => copilotProviderCardNotice = null);

          // Same cached token, now wired: the correction note still prints.
          await streamCopilot(
            entryAt(enterpriseHost),
            simpleContext(),
            CopilotOptions(
              githubToken: 'gh-gate-unwired',
              tokenManager: manager,
            ),
            backend.client(),
          ).toList();

          expect(backend.chatRequests, hasLength(2));
          expect(
            cards,
            hasLength(1),
            reason: 'the unwired request consumed no gate',
          );
        },
      );

      test('unrouteable mismatch: 401 is terminal with the named fix, '
          'one exchange, no retry (AC4, AC5)', () async {
        final backend = FakeCopilotBackend(endpointsApi: businessHost)
          ..chatHandler = (_) async => emptyResponse(401);

        final events = await streamCopilot(
          entryAt('https://copilot-proxy.corp.example/v1'),
          simpleContext(),
          const CopilotOptions(githubToken: 'gh-mismatch-proxy'),
          backend.client(),
        ).toList();

        expect(backend.exchangeCalls, 1, reason: 'AC5: no retry storm');
        expect(backend.chatCalls, 1, reason: 'a refresh cannot fix a host');
        final error = events.whereType<ErrorEvent>().single;
        final text = error.error.errorMessage!;
        expect(text, contains('api.business.githubcopilot.com'));
        expect(text, contains('copilot-proxy.corp.example'));
        expect(text, contains('/provider copilot'));
        expect(text.contains('verify it is valid'), isFalse);
        // E7: the message never carries credential material.
        expect(text.contains('gh-mismatch-proxy'), isFalse);
        expect(text.contains('cop-1'), isFalse);
      });

      test(
        'PAT mode: entry host kept, 401 never attempts an exchange (AC6)',
        () async {
          final backend = FakeCopilotBackend(endpointsApi: businessHost)
            ..chatHandler = (_) async => emptyResponse(401);

          final events = await streamCopilot(
            entryAt(enterpriseHost),
            simpleContext(),
            const CopilotOptions(githubToken: 'github_pat_PATMODE'),
            backend.client(),
          ).toList();

          expect(backend.exchangeCalls, 0, reason: 'gh-1606: no exchange');
          expect(backend.chatCalls, 1, reason: 'no refresh retry in PAT mode');
          expect(
            backend.chatRequests.single.url,
            Uri.parse('$enterpriseHost/chat/completions'),
            reason: 'no endpoints.api exists in PAT mode',
          );
          expect(events.whereType<ErrorEvent>(), isNotEmpty);
        },
      );
    });
  });
}
