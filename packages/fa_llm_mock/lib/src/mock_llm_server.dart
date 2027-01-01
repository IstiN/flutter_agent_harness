/// Scripted OpenAI-compatible mock LLM server for integration tests.
///
/// Binds a loopback HTTP server on an ephemeral port and answers
/// `POST <baseUrl>/chat/completions` (the exact path
/// `streamOpenAICompletions` builds: `{model.baseUrl}/chat/completions`)
/// with OpenAI-style SSE chunks carrying the scripted responses:
///
/// - [MockToolCall]: one streamed `tool_calls` delta plus
///   `finish_reason: "tool_calls"`.
/// - [MockText]: one `content` delta plus `finish_reason: "stop"`.
/// - [MockToolResultEcho]: a `content` response echoing back the text of
///   the last `role: "tool"` message in the request (what a real model
///   would quote); proves the tool result actually flowed through the
///   sandbox.
/// - [MockError]: HTTP error simulation — the requested status with a
///   JSON error body, surfaced by adapters as an error turn.
///
/// The script comes either from a config document
/// (`MockLlmScript.parse`) with per-user-message scenarios and response
/// queues, or programmatically via [enqueueToolCall]/[enqueueText]/
/// [enqueueToolResultEcho] (a plain FIFO queue). A request arriving with
/// nothing scripted gets an HTTP 500 JSON error, which the adapter
/// surfaces as an error turn (headless exit code 1). `GET .../models`
/// answers a minimal model list; everything else is 404.
///
/// Deterministic: no real LLM, no external network.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'mock_llm_script.dart';

/// One scenario's live routing state: the parsed [match]/[sticky] flags,
/// the deep-copied [queue], and the LAST served response (a sticky
/// scenario re-serves it once the queue runs dry).
final class _ScenarioQueue {
  _ScenarioQueue(this.match, this.sticky, List<MockResponse> responses)
    : queue = List.of(responses);

  final String match;
  final bool sticky;
  final List<MockResponse> queue;
  MockResponse? last;
}

final class MockLlmServer {
  MockLlmServer._(this._server, this.baseUrl)
    : _model = null,
      _scenarios = const [],
      _fallback = [];

  MockLlmServer._scripted(this._server, this.baseUrl, MockLlmScript script)
    : _model = script.model,
      // Deep-copy the queues: one server instance owns its pops, and the
      // same parsed script stays reusable for a second start().
      _scenarios = [
        for (final scenario in script.scenarios)
          _ScenarioQueue(scenario.match, scenario.sticky, scenario.responses),
      ],
      _fallback = List.of(script.responses);

  final HttpServer _server;
  final String? _model;
  final List<_ScenarioQueue> _scenarios;
  final List<MockResponse> _fallback;
  var _chatCalls = 0;
  final _chatBodies = <String>[];

  var _abortedRequests = 0;

  /// Connections the CLIENT hung up on mid-request or mid-response (the
  /// crash-test norm: a PTY test SIGKILLs the CLI while a turn is in
  /// flight). Diagnostics only — served behavior is unchanged.
  int get abortedRequests => _abortedRequests;

  /// The base URL to pass as the CLI's `--base-url` (trailing `/v1`, so the
  /// adapter's `{baseUrl}/chat/completions` lands on `/v1/chat/completions`).
  final String baseUrl;

  /// The bound loopback port (derived from [baseUrl]).
  int get port => Uri.parse(baseUrl).port;

  /// Starts the server on a loopback ephemeral port with an empty script
  /// (script it programmatically via the `enqueue*` methods), or from a
  /// parsed [script] with scenarios and a fallback queue.
  static Future<MockLlmServer> start({MockLlmScript? script}) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final mock = script == null
        ? MockLlmServer._(server, 'http://127.0.0.1:${server.port}/v1')
        : MockLlmServer._scripted(
            server,
            'http://127.0.0.1:${server.port}/v1',
            script,
          );
    server.listen((HttpRequest request) => unawaited(mock._serve(request)));
    return mock;
  }

  /// How many `/chat/completions` requests were served so far.
  int get chatCalls => _chatCalls;

  /// Raw bodies of the served `/chat/completions` requests, in call order
  /// — lets tests assert on the exact wire payload (e.g. the `tools`
  /// array) without changing any scripted behavior.
  List<String> get chatBodies => List.unmodifiable(_chatBodies);

  /// Scripts the next programmatic response as a streamed tool call.
  void enqueueToolCall(String name, String argumentsJson) {
    _fallback.add(MockToolCall(name, argumentsJson));
  }

  /// Scripts the next programmatic response as a plain assistant text
  /// message.
  void enqueueText(String text) {
    _fallback.add(MockText(text));
  }

  /// Scripts the next programmatic response as assistant text echoing the
  /// last tool result content from the request.
  void enqueueToolResultEcho() {
    _fallback.add(const MockToolResultEcho());
  }

  /// Closes the server and every open connection.
  Future<void> stop() => _server.close(force: true);

  /// Serves one request, tolerating CLIENT-side connection aborts (gh-1538
  /// rework: run 38122663643's shard-2 red — `subagent_board_pty_test.dart`
  /// took the unhandled-zone-error attribution for exactly this leak; the
  /// fix on `fix/1385-pty-steering-flake` was never merged). A PTY test's
  /// `hardKill` (SIGKILL of the CLI) lands wherever the scheduler decides —
  /// including mid-request-send, so the server's parser sees a
  /// half-delivered body and `_HttpIncoming.listen` rethrows the parser's
  /// `HttpException("Connection closed while receiving data")` carrying the
  /// request-line path (`uri = /v1/chat/completions`). Unguarded, that
  /// error escaped `_handle` into `HttpServer.listen`'s handler-error sink —
  /// an UNHANDLED ZONE ERROR in the test isolate, which dart test attributes
  /// to whichever test is active. Tolerated here instead: the client is
  /// gone, nothing can consume a response, and the scripted queue stays
  /// aligned (the aborted request never reached `_nextEntry`, so no
  /// response is popped).
  ///
  /// Deliberately CLASS-based (HttpException / SocketException — dart:io's
  /// dead-peer shapes for the read and write legs) rather than
  /// message-matching: SDK versions word these differently, and a mock must
  /// never turn a client death into a red test. Any other error still
  /// propagates loudly (script misuse surfaces as 500 responses, never as
  /// handler exceptions).
  Future<void> _serve(HttpRequest request) async {
    try {
      await _handle(request);
    } on HttpException {
      _abortedRequests++;
    } on SocketException {
      _abortedRequests++;
    }
  }

  Future<void> _handle(HttpRequest request) async {
    final path = request.uri.path;
    if (request.method == 'POST' && path.endsWith('/chat/completions')) {
      await _handleChat(request);
      return;
    }
    if (request.method == 'GET' && path.endsWith('/models')) {
      await _respondJson(request, 200, {
        'object': 'list',
        'data': [
          {'id': _model ?? 'mock-model', 'object': 'model'},
        ],
      });
      return;
    }
    await _respondJson(request, 404, {
      'error': {'message': 'mock: $path'},
    });
  }

  Future<void> _handleChat(HttpRequest request) async {
    final body = await utf8.decoder.bind(request).join();
    _chatCalls++;
    _chatBodies.add(body);
    final entry = _nextEntry(body);
    if (entry == null) {
      await _respondJson(request, 500, {
        'error': {'message': 'mock: script exhausted after $_chatCalls calls'},
      });
      return;
    }
    switch (entry) {
      case MockError(:final status, :final message):
        await _respondJson(request, status, {
          'error': {'message': message},
        });
      case MockToolCall(:final name, :final argumentsJson):
        await _respondSse(request, [
          _chunk(_toolCallDelta(name, argumentsJson), null),
          _chunk(const {}, 'tool_calls'),
        ]);
      case MockToolResultEcho():
        await _respondSse(request, [
          _chunk({'content': _lastToolResultText(body)}, null),
          _chunk(const {}, 'stop'),
        ]);
      case MockText(:final text):
        await _respondSse(request, [
          _chunk({'content': text}, null),
          _chunk(const {}, 'stop'),
        ]);
    }
  }

  /// Pops the next scripted response: the first scenario whose [match] is
  /// a substring of the last user message, else the fallback queue. A
  /// matched-but-empty scenario stays exhausted (500) — it owns the
  /// conversation once matched — unless it is sticky, which keeps serving
  /// its LAST response forever (background-noise tolerance, gh-1171).
  MockResponse? _nextEntry(String body) {
    final user = _lastUserText(body);
    for (final scenario in _scenarios) {
      if (scenario.match.isEmpty || user.contains(scenario.match)) {
        if (scenario.queue.isNotEmpty) {
          final next = scenario.queue.removeAt(0);
          scenario.last = next;
          return next;
        }
        return scenario.sticky ? scenario.last : null;
      }
    }
    return _fallback.isEmpty ? null : _fallback.removeAt(0);
  }

  /// The text of the last `role: "tool"` message in the request body, or a
  /// marker when the request carried none.
  String _lastToolResultText(String body) {
    final decoded = _decode(body);
    final messages = _messagesOf(decoded);
    for (final message in messages.reversed) {
      if (message is Map && message['role'] == 'tool') {
        return _contentText(message['content']);
      }
    }
    return 'mock: request had no tool result';
  }

  /// The content of the last `role: "user"` message in the request body,
  /// or '' when the request carried none.
  String _lastUserText(String body) {
    final decoded = _decode(body);
    final messages = _messagesOf(decoded);
    for (final message in messages.reversed) {
      if (message is Map && message['role'] == 'user') {
        return _contentText(message['content']);
      }
    }
    return '';
  }

  static Object? _decode(String body) {
    try {
      return jsonDecode(body);
    } on FormatException {
      return null;
    }
  }

  static List<Object?> _messagesOf(Object? decoded) {
    if (decoded is! Map) return const [];
    final messages = decoded['messages'];
    return messages is List ? messages : const [];
  }

  /// String content rides as-is; OpenAI array content contributes its
  /// `text` parts joined by newlines.
  static String _contentText(Object? content) {
    if (content is String) return content;
    if (content is List) {
      return [
        for (final part in content)
          if (part is Map && part['text'] is String) part['text'] as String,
      ].join('\n');
    }
    return jsonEncode(content);
  }

  Map<String, dynamic> _toolCallDelta(String name, String argumentsJson) {
    return {
      'tool_calls': [
        {
          'index': 0,
          'id': 'call_mock_$_chatCalls',
          'type': 'function',
          'function': {'name': name, 'arguments': argumentsJson},
        },
      ],
    };
  }

  Map<String, dynamic> _chunk(Map<String, dynamic> delta, String? finish) {
    return {
      'id': 'chatcmpl-mock-$_chatCalls',
      'object': 'chat.completion.chunk',
      'model': _model ?? 'mock-model',
      'choices': [
        {'index': 0, 'delta': delta, 'finish_reason': finish},
      ],
    };
  }

  Future<void> _respondSse(
    HttpRequest request,
    List<Map<String, dynamic>> chunks,
  ) async {
    // SSE carries UTF-8 by spec; without an explicit charset dart:io
    // defaults a text/* content type to latin-1 and `write` throws
    // "Contains invalid characters" on the first non-Latin-1 character
    // (an echoed tool result with ✓/→ is enough — gh-2891 E2E).
    request.response.headers.contentType = ContentType(
      'text',
      'event-stream',
      charset: 'utf-8',
    );
    final buffer = StringBuffer();
    for (final chunk in chunks) {
      buffer.write('data: ${jsonEncode(chunk)}\n\n');
    }
    buffer.write('data: [DONE]\n\n');
    request.response.write(buffer.toString());
    await request.response.close();
  }

  Future<void> _respondJson(
    HttpRequest request,
    int status,
    Object? body,
  ) async {
    request.response.statusCode = status;
    request.response.headers.contentType = ContentType.json;
    request.response.write(jsonEncode(body));
    await request.response.close();
  }
}
