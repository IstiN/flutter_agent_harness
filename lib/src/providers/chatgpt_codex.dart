/// Codex Responses API adapter for a ChatGPT OAuth session.
library;

import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../cancel_token.dart';
import '../context.dart';
import '../event_stream.dart';
import '../model.dart';
import '../rate_limit_info.dart';
import '../session/uuid.dart';
import '../types.dart';
import 'chatgpt_oauth.dart';
import 'codex_transport.dart';
import 'provider_tuning.dart' show providerStreamIdleTimeoutForUrl;
import 'stall_sentinel.dart' show providerIdleStallFired;
import 'provider_common.dart';

typedef ChatGptCredentialsPersist = FutureOr<void> Function(String encoded);

AssistantMessageEventStream streamChatGptCodex(
  Model model,
  Context context, {
  required String credentials,
  ChatGptCredentialsPersist? onCredentialsRefreshed,
  CancelToken? cancelToken,
  http.Client? client,
}) {
  final events = AssistantMessageEventStream();
  // No injected client: the shared keep-alive client (never closed per call).
  final httpClient = client ?? sharedProviderHttpClient();
  final state = ProviderStreamState(model);
  final session = _ChatGptCodexSession(
    model,
    context,
    credentials,
    onCredentialsRefreshed,
    events,
    state,
    cancelToken,
    httpClient,
  );
  unawaited(
    runProviderStream(
      events,
      state,
      cancelToken,
      httpClient,
      ownsClient: false, // shared or injected — never closed per call
      body: session.run,
    ),
  );
  return events;
}

/// Converts harness history into Responses API `input` items (issue #705).
///
/// Wire grammar (the invariant this converter owns): assistant tool calls
/// serialize as TOP-LEVEL `function_call` items and tool results as
/// top-level `function_call_output` items — never as message content-part
/// slots. The message content-part enum admits only
/// `input_text`/`output_text`/`input_image`; a nested `function_call` is a
/// hard 400 (`Invalid value: 'function_call'`) that repeats on EVERY replay,
/// bricking a session switched from another provider mid-flight.
///
/// Sanitize-on-switch: the conversion is total and runs statelessly on every
/// request (image-registry precedent), so a history authored by any other
/// provider re-shapes to valid responses items, and a session poisoned under
/// the previous converter un-bricks on the first post-fix turn with no
/// manual JSONL surgery. Unconvertible records degrade instead of emitting
/// grammar-invalid items: an assistant record with no text and no tool calls
/// (thinking/image-only from another provider) is skipped; a tool result
/// with no text (image-only) degrades its output to
/// [responsesOmittedToolResultNote].
List<Map<String, dynamic>> responsesInputItems(List<Message> messages) => [
  for (final message in messages) ..._inputItemsFor(message),
];

/// The note text that replaces a tool result with no convertible content
/// once history is re-shaped for the responses wire (issue #705).
const responsesOmittedToolResultNote =
    '(earlier tool result omitted after provider switch)';

List<Map<String, dynamic>> _inputItemsFor(Message message) {
  if (message is UserMessage) {
    return [
      {'role': 'user', 'content': _userInputContent(message.content)},
    ];
  }
  if (message is ToolResultMessage) {
    return [_functionCallOutputItem(message)];
  }
  final assistant = message as AssistantMessage;
  final textParts = [
    for (final item in assistant.content)
      if (item is TextContent) {'type': 'output_text', 'text': item.text},
  ];
  final functionCalls = [
    for (final item in assistant.content)
      if (item is ToolCall)
        {
          'type': 'function_call',
          'call_id': item.id,
          'name': item.name,
          'arguments': jsonEncode(item.arguments),
        },
  ];
  // A record with no convertible blocks (thinking/image-only, authored by
  // another provider) is skipped rather than emitted as a content-less
  // message item — the pre-fix shape that hard-400s on replay.
  if (textParts.isEmpty && functionCalls.isEmpty) return const [];
  return [
    if (textParts.isNotEmpty) {'role': 'assistant', 'content': textParts},
    ...functionCalls,
  ];
}

Map<String, dynamic> _functionCallOutputItem(ToolResultMessage message) {
  final output = [
    for (final item in message.content)
      if (item is TextContent) {'type': 'input_text', 'text': item.text},
  ];
  return {
    'type': 'function_call_output',
    'call_id': message.toolCallId,
    // An image-only or empty result still answers its call: degrade to the
    // named note instead of an empty output array.
    'output': output.isEmpty
        ? [
            {'type': 'input_text', 'text': responsesOmittedToolResultNote},
          ]
        : output,
  };
}

List<Map<String, dynamic>> _userInputContent(Object content) =>
    switch (content) {
      String text => [
        {'type': 'input_text', 'text': text},
      ],
      List<ContentBlock> blocks => [
        for (final block in blocks)
          if (block is TextContent) {'type': 'input_text', 'text': block.text},
      ],
      _ => const [],
    };

/// Describes the first Responses item/content-grammar violation in a
/// converted `input` list, or null when the payload is valid (issue #705).
///
/// This is the assertion half of sanitize-on-switch: the converter above is
/// expected to always produce valid items, so a non-null result names the
/// exact outbound record behind a grammar-shaped provider 400 (E5) instead
/// of leaving a bare body to decode. Content parts are checked against the
/// union of per-role part types (`input_text`/`input_image`/`output_text`);
/// the poison class is a type outside that set, not a role mixup.
String? firstResponsesGrammarViolation(List<Map<String, dynamic>> input) {
  for (var i = 0; i < input.length; i++) {
    final violation = _inputItemViolation(input[i]);
    if (violation != null) return 'input item $i: $violation';
  }
  return null;
}

/// The grammar violation of one converted input item, or null.
String? _inputItemViolation(Map<String, dynamic> item) {
  final type = item['type'] as String? ?? 'message';
  switch (type) {
    case 'message':
      return _messageItemViolation(item);
    case 'function_call':
      return item['call_id'] is String && item['name'] is String
          ? null
          : 'function_call is missing call_id/name';
    case 'function_call_output':
      return item['call_id'] is String && item['output'] is List
          ? null
          : 'function_call_output is missing call_id/output';
    default:
      return "unknown item type '$type'";
  }
}

/// The grammar violation of a message item's content list, or null.
String? _messageItemViolation(Map<String, dynamic> item) {
  final content = item['content'];
  if (content is! List) return 'message content is not a list';
  for (final part in content) {
    final partType = part is Map ? part['type'] : null;
    if (partType is! String) return 'message has a malformed content part';
    if (!_messageContentPartTypes.contains(partType)) {
      return "content part type '$partType' is not a valid message content "
          'part';
    }
  }
  return null;
}

/// The content part types the Responses API admits inside a message item.
const _messageContentPartTypes = {'input_text', 'output_text', 'input_image'};

/// Body markers of the Responses item/content-grammar rejection family,
/// matched case-insensitively against 400 bodies (issue #705 E5).
const _grammarRejectionSignatures = [
  'invalid value',
  'content part',
  'input item',
];

/// Whether a 400 [body] looks like a Responses grammar rejection.
bool _looksLikeGrammarRejection(String body) {
  final normalized = body.toLowerCase();
  return _grammarRejectionSignatures.any(normalized.contains);
}

final class _ChatGptCodexSession {
  _ChatGptCodexSession(
    this.model,
    this.context,
    this.encodedCredentials,
    this.onCredentialsRefreshed,
    this.events,
    this.state,
    this.cancelToken,
    this.client,
  );

  final Model model;
  final Context context;
  final String encodedCredentials;
  final ChatGptCredentialsPersist? onCredentialsRefreshed;
  final AssistantMessageEventStream events;
  final ProviderStreamState state;
  final CancelToken? cancelToken;
  final http.Client client;
  final _SseAccumulator _sse = _SseAccumulator();
  final CodexCookieJar _cookies = CodexCookieJar();

  /// Stable per-turn Codex telemetry ids; retries within the turn reuse
  /// them so the backend can correlate attempts.
  final String _sessionId = uuidv7();
  final String _threadId = uuidv7();

  /// Cookie header value captured before the latest request went out.
  String? _cookiesBeforeRequest;

  Future<void> run() async {
    // Issue #1704: the full OAuth blob is the primary shape, but a queue
    // entry (or env var) may carry a plain Bearer access token. Decode
    // failure degrades to raw-bearer use: no proactive refresh, and a 401
    // surfaces as the auth death it is (a refresh cannot work without a
    // refresh token) so the queue fails over instead of throwing
    // FormatException before the first request.
    final decoded = tryDecodeChatGptCredentials(encodedCredentials);
    final rawBearer = decoded == null;
    var credentials =
        decoded ??
        ChatGptOAuthCredentials(
          accessToken: encodedCredentials,
          refreshToken: '',
          idToken: '',
        );
    if (!rawBearer && credentials.needsRefresh(DateTime.now())) {
      // Proactive: the access token is at/past expiry minus skew.
      credentials = await _refreshCredentials(
        credentials,
        reason: ChatGptTokenRefreshReason.proactiveExpiry,
      );
    }
    var refreshedOn401 = false;
    var replayedCookies = false;
    var response = await _request(credentials);
    while (true) {
      if (response.statusCode == 401 && !refreshedOn401 && !rawBearer) {
        // Reactive backstop: refresh once, persist, retry.
        refreshedOn401 = true;
        await response.stream.drain();
        credentials = await _refreshCredentials(
          credentials,
          reason: ChatGptTokenRefreshReason.unauthorizedRecovery,
        );
        response = await _request(credentials);
        continue;
      }
      if (!_isCloudflareChallenge(response)) break;
      await response.stream.drain();
      if (replayedCookies || !_learnedCookies()) {
        throw StateError(
          'ChatGPT responded with a Cloudflare challenge that cookie '
          'replay could not clear. Re-authenticate with '
          '`fa /provider chatgpt oauth` or retry later.',
        );
      }
      // Replay the freshly learned Cloudflare cookies once.
      replayedCookies = true;
      response = await _request(credentials);
    }
    if (response.statusCode != 200) {
      throw await _httpError(response);
    }
    events.push(StartEvent(partial: state.snapshot()));
    await _consumeSseLines(response);
    _sse.finish(_handleEvent);
    _finish();
  }

  /// Consumes the SSE byte stream line by line under the stream-idle
  /// watchdog (issue #1036 review round 1): codex bypasses the shared
  /// [createSseIterator], so without this a connected-but-silent endpoint
  /// hung the turn forever after headers arrived. No decoded line for
  /// [effectiveProviderStreamIdleTimeout] errors the turn (the resolver can
  /// fail over) and the finally-cancel detaches the byte pipeline — the
  /// issue-#921 safe abandonment this bypass would otherwise lose. The
  /// cancel token detaches at once too (issue #1121 review round 1): an
  /// abort during a silent stretch must not wait for the next line or the
  /// idle watchdog.
  Future<void> _consumeSseLines(http.StreamedResponse response) async {
    // Issue #1554, review round 1: the model's request-scoped idle window
    // wins; WITHOUT a model override the same URL-keyed tuning table
    // createSseIterator consults applies (a streamIdleTimeoutMs-only
    // registry entry must scope the codex bypass too, not just the shared
    // iterator path).
    final tunedIdle = response.request?.url == null
        ? effectiveProviderStreamIdleTimeout
        : providerStreamIdleTimeoutForUrl(response.request!.url);
    final idle = model.streamIdleTimeout ?? tunedIdle;
    // The stall line names the override of THE LEG THAT RAN — an idle-only
    // model scope is named here; a model without a scoped idle leg keeps
    // the bare stall text (per-leg labels, review round 1).
    final scopedNote = model.streamIdleTimeout == null
        ? ''
        : ' — idle window ${providerWindowLabel(idle)} '
              '(${model.timeoutScopeLabel})';
    final lines = StreamIterator<String>(
      response.stream.transform(utf8.decoder).transform(const LineSplitter()),
    );
    final token = cancelToken;
    if (token != null) {
      // Same prompt-abort latency createSseIterator gives every other
      // adapter; the finally-cancel below stays as the backstop.
      unawaited(
        token.onCancel.then((_) async {
          await lines.cancel().catchError((_) {});
        }),
      );
    }
    try {
      while (await lines.moveNext().timeout(
        idle,
        onTimeout: () {
          // gh-1395 review round 1: the codex bypass's idle watchdog must
          // name the stall like every other watchdog — the pinned trace
          // line + the payload dump (the evidence stays replayable).
          providerIdleStallFired(response, idle);
          throw TimeoutException(
            'chatgpt-codex ${redactProviderUrl(_endpoint)} stalled: no SSE '
            'bytes for ${idle.inSeconds}s (stream idle timeout$scopedNote)',
          );
        },
      )) {
        cancelToken?.throwIfCancelled();
        _sse.add(lines.current, _handleEvent);
      }
    } finally {
      // Detach on every exit short of a clean stream end (idle watchdog,
      // abort): a flaky link's late failure must find an owned sink, not a
      // handlerless chain.
      unawaited(lines.cancel().then((_) {}, onError: (Object _) {}));
    }
    // A cancel that fired mid-silence unblocked the loop above — surface
    // it as the abort it is instead of finishing a phantom message.
    cancelToken?.throwIfCancelled();
  }

  Uri get _endpoint => Uri.parse('${model.baseUrl}/responses');

  Future<http.StreamedResponse> _request(
    ChatGptOAuthCredentials credentials,
  ) async {
    final uri = _endpoint;
    // Snapshot before the send/store sequence: `_learnedCookies()` must
    // diff against exactly what this request carried, never the post-store
    // jar of the same response.
    final cookieHeader = _cookies.cookieHeader(uri);
    _cookiesBeforeRequest = cookieHeader;
    final request = http.Request('POST', uri)
      ..headers.addAll({
        'content-type': 'application/json',
        'accept': 'text/event-stream',
        ...codexRequestHeaders(
          accessToken: credentials.accessToken,
          accountId: credentials.accountId,
          sessionId: _sessionId,
          threadId: _threadId,
        ),
        'cookie': ?cookieHeader,
        // Model headers go last so they can override the defaults.
        ...?model.headers,
      })
      ..body = jsonEncode(_requestBody());
    // Issue #1121 (review round 1): route through the SHARED watched send —
    // the hand-rolled `.timeout` below predated it, so a codex connect
    // stall got the watchdog but not the bounded zero-byte retry every
    // other adapter has, and a user abort during a wedged connect waited
    // out the full watchdog instead of propagating. Raw send (no
    // redirect/validity layer): Cloudflare cookies must be stored from
    // error responses too, and the challenge replay above owns that flow.
    final response = await sendWatchedProviderRequest(
      client,
      request,
      cancelToken,
      // Issue #1554: the model's request-scoped watchdog windows ride the
      // send — null falls through to the per-provider table, then global.
      // The scope label cites THE LEG THAT RAN: a model without a scoped
      // connect leg keeps the bare stall text (review round 1).
      connectTimeout: model.connectTimeout,
      timeoutSource: model.connectTimeout == null
          ? null
          : model.timeoutScopeLabel,
    );
    // Cloudflare sets its cookies even on error responses — store always.
    _cookies.store(uri, response.headers);
    return response;
  }

  Future<ChatGptOAuthCredentials> _refreshCredentials(
    ChatGptOAuthCredentials credentials, {
    ChatGptTokenRefreshReason reason =
        ChatGptTokenRefreshReason.proactiveExpiry,
  }) async {
    final fresh = await refreshChatGptCredentials(
      credentials,
      client: client,
      reason: reason,
    );
    await onCredentialsRefreshed?.call(fresh.encode());
    return fresh;
  }

  /// Whether the response looks like a Cloudflare challenge: outright 403,
  /// or 404/429 carrying a mitigation marker or an HTML body.
  bool _isCloudflareChallenge(http.StreamedResponse response) {
    final status = response.statusCode;
    if (status == 403) return true;
    if (status != 404 && status != 429) return false;
    return _header(response.headers, 'cf-mitigated') != null ||
        (_header(response.headers, 'content-type') ?? '').contains('text/html');
  }

  /// Whether the jar learned a cookie name it did not hold before the last
  /// request — the signal that a retry can carry fresh Cloudflare cookies.
  bool _learnedCookies() {
    final before = _cookiesBeforeRequest;
    final after = _cookies.cookieHeader(_endpoint);
    if (after == null) return false;
    if (before == null) return true;
    final beforeNames = {
      for (final pair in before.split('; ')) pair.split('=').first,
    };
    return after
        .split('; ')
        .any((pair) => !beforeNames.contains(pair.split('=').first));
  }

  /// Case-insensitive header lookup (header casing varies by hop).
  String? _header(Map<String, String> headers, String name) {
    for (final entry in headers.entries) {
      if (entry.key.toLowerCase() == name) return entry.value;
    }
    return null;
  }

  /// Builds the error for a non-200 response; a 429 decodes into a
  /// structured [RateLimitInfo] (issue #867) — reset advertised in the
  /// body or the `x-codex-*` headers — and renders human at the shared
  /// choke point ([formatProviderError]). The raw payload stays on
  /// `rateLimit.rawBody` for diagnostics, out of the rendered message.
  /// This endpoint IS the ChatGPT surface, so the plan title carries the
  /// [RateLimitInfo.withBrand] enrichment; the shared parse layer itself
  /// stays provider-neutral.
  Future<ProviderHttpError> _httpError(http.StreamedResponse response) async {
    final body = await response.stream.bytesToString();
    var message = body;
    final codex = response.statusCode == 429
        ? parseCodexRateLimits(response.headers)
        : null;
    final headerReset = codex?.primary?.resetsAt ?? codex?.secondary?.resetsAt;
    var rateLimit = parseRateLimitInfo(
      statusCode: response.statusCode,
      body: body,
      headers: response.headers,
      headerResetsAt: headerReset,
      limitKind: headerReset == null || codex == null
          ? null
          : codex.limitName ??
                // Name the window that actually supplied the reset —
                // when both are advertised, that is primary.
                (codex.primary?.resetsAt == headerReset
                    ? 'primary'
                    : 'secondary'),
    );
    if (rateLimit != null) rateLimit = rateLimit.withBrand('ChatGPT');
    // Issue #705 E5: a grammar-shaped 400 never stays bare — name the
    // suspect outbound item and the recovery path, so a session that still
    // fails after sanitize reports WHY instead of looping on a raw 400.
    if (response.statusCode == 400 && _looksLikeGrammarRejection(body)) {
      message = '$message\n${_grammarRejectionAnnotation()}';
    }
    return ProviderHttpError(
      response.statusCode,
      message,
      // Case-insensitive, like the structured parse above — a canonical
      // `Retry-After:` (HTTP/1.1 casing) must reach the rotation cooldown.
      retryAfter: parseRetryAfter(_header(response.headers, 'retry-after')),
      rateLimit: rateLimit,
    );
  }

  /// Names the suspect outbound item behind a grammar rejection plus the
  /// recovery hint. Sanitize already re-shapes history on every request, so
  /// a rejection here is a converter gap — the validator says which record.
  String _grammarRejectionAnnotation() {
    final input = responsesInputItems(
      downgradeUnsupportedImages(context.messages, model),
    );
    final violation = firstResponsesGrammarViolation(input);
    final suspect = violation ?? 'first of ${input.length} converted items';
    return '[fa] The Responses API rejected the outbound item/content '
        'grammar ($suspect). Outbound history is re-sanitized for the '
        'responses wire on every request; if this repeats, run /compact or '
        'start a fresh session.';
  }

  Map<String, dynamic> _requestBody() => {
    'model': model.id,
    'stream': true,
    // The ChatGPT Codex backend rejects server-side storage.
    'store': false,
    if (context.systemPrompt?.isNotEmpty ?? false)
      'instructions': context.systemPrompt,
    'input': responsesInputItems(
      downgradeUnsupportedImages(context.messages, model),
    ),
    if (context.tools?.isNotEmpty ?? false)
      'tools': [
        for (final tool in context.tools!)
          {
            'type': 'function',
            'name': tool.name,
            'description': tool.description,
            'parameters': tool.parameters,
          },
      ],
  };

  void _handleEvent(String? event, String data) {
    if (data == '[DONE]') return;
    final value = _decodeEvent(data);
    if (value == null) return;
    _dispatchEvent(event ?? value['type'] as String?, value);
  }

  /// Decodes the SSE data into a typed map; null when not a JSON object.
  Map<String, dynamic>? _decodeEvent(String data) {
    final decoded = jsonDecode(data);
    if (decoded is! Map) return null;
    return decoded.cast<String, dynamic>();
  }

  /// Routes the event type to the streaming handler.
  void _dispatchEvent(String? type, Map<String, dynamic> value) {
    if (_handleTextEvent(type, value)) return;
    if (_handleReasoningEvent(type, value)) return;
    if (_handleToolEvent(type, value)) return;
    if (_handleItemEvent(type, value)) return;
    _handleLifecycleEvent(type, value);
  }

  bool _handleTextEvent(String? type, Map<String, dynamic> value) {
    switch (type) {
      case 'response.output_text.delta':
        _textDelta(value['delta'] as String? ?? '');
      case 'response.output_text.done':
        _endText();
      default:
        return false;
    }
    return true;
  }

  bool _handleToolEvent(String? type, Map<String, dynamic> value) {
    switch (type) {
      case 'response.function_call_arguments.delta':
        _toolDelta(value);
      case 'response.function_call_arguments.done':
        _endTool();
      default:
        return false;
    }
    return true;
  }

  /// Reasoning deltas surface as a thinking block; the summary bookkeeping
  /// events carry nothing new for the transcript.
  bool _handleReasoningEvent(String? type, Map<String, dynamic> value) {
    switch (type) {
      case 'response.reasoning_summary_text.delta':
      case 'response.reasoning_text.delta':
        _thinkingDelta(value['delta'] as String? ?? '');
      case 'response.reasoning_summary_text.done':
      case 'response.reasoning_summary_part.added':
      case 'response.custom_tool_call_input.delta':
        break;
      default:
        return false;
    }
    return true;
  }

  /// `output_item` events pre-bind blocks (so argument streams without a
  /// `call_id` still bind) and close them out.
  bool _handleItemEvent(String? type, Map<String, dynamic> value) {
    switch (type) {
      case 'response.output_item.added':
        final item = value['item'];
        if (item is Map && item['type'] == 'function_call') {
          _ensureTool(
            item['call_id'] as String? ?? '',
            item['name'] as String? ?? '',
          );
        }
      case 'response.output_item.done':
        final item = value['item'];
        if (item is Map) {
          switch (item['type']) {
            case 'function_call':
              _endTool();
            case 'message':
              _endText();
          }
        }
      default:
        return false;
    }
    return true;
  }

  void _handleLifecycleEvent(String? type, Map<String, dynamic> value) {
    switch (type) {
      case 'response.created':
      case 'response.in_progress':
      case 'response.completed':
        _setResponse(value['response']);
      case 'response.failed':
        _handleFailed(value);
      case 'response.incomplete':
        _handleIncomplete(value);
    }
  }

  /// Terminal mid-stream failure: close the in-flight blocks so partial
  /// text stays visible, record the error on the state, and throw —
  /// `runProviderStream` converts the throw into the terminal `ErrorEvent`
  /// (errors-as-events invariant; the same termination path the OpenAI and
  /// Anthropic adapters use). Nothing escapes the adapter.
  Never _terminateWithError(String message) {
    _endThinking();
    _endText();
    _endTool();
    state
      ..stopReason = StopReason.error
      ..errorMessage = message;
    throw StateError(message);
  }

  /// Extracts the error message from a `response.failed` payload and ends
  /// the stream as a terminal error.
  Never _handleFailed(Map<String, dynamic> value) {
    final response = value['response'];
    final error = response is Map ? response['error'] : null;
    _terminateWithError(
      error is Map
          ? '${error['message'] ?? 'ChatGPT response failed'}'
          : 'ChatGPT response failed',
    );
  }

  /// `response.incomplete` is terminal: the turn ended early (token cap,
  /// content filter) and never completed.
  Never _handleIncomplete(Map<String, dynamic> value) {
    final response = value['response'];
    final details = response is Map ? response['incomplete_details'] : null;
    final reason = details is Map ? details['reason'] as String? : null;
    _terminateWithError(
      'ChatGPT response incomplete '
      '(${reason?.isNotEmpty == true ? reason : 'unknown'})',
    );
  }

  void _setResponse(Object? raw) {
    if (raw is! Map) return;
    state.responseId = raw['id'] as String? ?? state.responseId;
    state.responseModel = raw['model'] as String? ?? state.responseModel;
    final usage = raw['usage'];
    if (usage is Map) {
      final input = usage['input_tokens'] as int? ?? 0;
      final output = usage['output_tokens'] as int? ?? 0;
      state.usage = Usage(
        input: input,
        output: output,
        cacheRead: 0,
        cacheWrite: 0,
        totalTokens: usage['total_tokens'] as int? ?? input + output,
        cost: const UsageCost(),
      );
    }
  }

  TextStreamingBlock? _text;
  ToolCallStreamingBlock? _tool;
  ThinkingStreamingBlock? _thinking;
  TextStreamingBlock _ensureText() {
    final existing = _text;
    if (existing != null) return existing;
    final block = TextStreamingBlock();
    _text = block;
    state.blocks.add(block);
    events.push(
      TextStartEvent(
        contentIndex: state.blocks.length - 1,
        partial: state.snapshot(),
      ),
    );
    return block;
  }

  void _textDelta(String delta) {
    if (delta.isEmpty) return;
    final block = _ensureText();
    block.text.write(delta);
    events.push(
      TextDeltaEvent(
        contentIndex: state.blocks.indexOf(block),
        delta: delta,
        partial: state.snapshot(),
      ),
    );
  }

  void _endText() {
    final block = _text;
    if (block != null) {
      pushBlockEndEvent(events, state.blocks, block, state.snapshot);
    }
    _text = null;
  }

  ToolCallStreamingBlock _ensureTool(String id, String name) {
    final existing = _tool;
    if (existing != null) return existing;
    final block = ToolCallStreamingBlock(id: id, name: name);
    _tool = block;
    state.blocks.add(block);
    events.push(
      ToolCallStartEvent(
        contentIndex: state.blocks.length - 1,
        partial: state.snapshot(),
      ),
    );
    return block;
  }

  void _toolDelta(Map<String, dynamic> value) {
    final block = _ensureTool(
      value['call_id'] as String? ?? '',
      value['name'] as String? ?? '',
    );
    final delta = value['delta'] as String? ?? '';
    block.partialArgs.write(delta);
    events.push(
      ToolCallDeltaEvent(
        contentIndex: state.blocks.indexOf(block),
        delta: delta,
        partial: state.snapshot(),
      ),
    );
  }

  ThinkingStreamingBlock _ensureThinking() {
    final existing = _thinking;
    if (existing != null) return existing;
    final block = ThinkingStreamingBlock();
    _thinking = block;
    state.blocks.add(block);
    events.push(
      ThinkingStartEvent(
        contentIndex: state.blocks.length - 1,
        partial: state.snapshot(),
      ),
    );
    return block;
  }

  void _thinkingDelta(String delta) {
    if (delta.isEmpty) return;
    final block = _ensureThinking();
    block.thinking.write(delta);
    events.push(
      ThinkingDeltaEvent(
        contentIndex: state.blocks.indexOf(block),
        delta: delta,
        partial: state.snapshot(),
      ),
    );
  }

  void _endThinking() {
    final block = _thinking;
    if (block != null) {
      pushBlockEndEvent(events, state.blocks, block, state.snapshot);
    }
    _thinking = null;
  }

  void _endTool() {
    final block = _tool;
    if (block != null) {
      pushBlockEndEvent(events, state.blocks, block, state.snapshot);
    }
    _tool = null;
  }

  void _finish() {
    _endThinking();
    _endText();
    _endTool();
    state.stopReason =
        state.blocks.any((block) => block is ToolCallStreamingBlock)
        ? StopReason.toolUse
        : StopReason.stop;
    events.push(DoneEvent(reason: state.stopReason, message: state.snapshot()));
  }
}

final class _SseAccumulator {
  String? _event;
  final _data = <String>[];
  void add(String line, void Function(String?, String) onEvent) {
    if (line.isEmpty) {
      _emit(onEvent);
      return;
    }
    if (line.startsWith('event:')) _event = line.substring(6).trim();
    if (line.startsWith('data:')) _data.add(line.substring(5).trimLeft());
  }

  void finish(void Function(String?, String) onEvent) => _emit(onEvent);
  void _emit(void Function(String?, String) onEvent) {
    if (_data.isNotEmpty) onEvent(_event, _data.join('\n'));
    _event = null;
    _data.clear();
  }
}
