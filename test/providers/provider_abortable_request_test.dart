/// A cancelled attempt must ABORT its provider request: package:http's
/// `AbortableRequest` fires the client's abort trigger when the run token
/// cancels (user stop, idle watchdog, the loop's steering interrupt), so
/// the server generation stops instead of running in parallel with the
/// resubmitted request (billing and streaming two answers at once).
library;

import 'dart:async';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

void main() {
  test('newProviderRequest is abortable only with a cancel token', () {
    final plain = newProviderRequest('POST', Uri.parse('https://x.test/v1'));
    expect(plain, isNot(isA<http.Abortable>()));

    final source = CancelTokenSource();
    final abortable = newProviderRequest(
      'POST',
      Uri.parse('https://x.test/v1'),
      cancelToken: source.token,
    );
    expect(abortable, isA<http.Abortable>());
    var aborted = false;
    (abortable as http.Abortable).abortTrigger!.then((_) => aborted = true);
    source.cancel();
    return Future<void>.delayed(const Duration(milliseconds: 10)).then((_) {
      expect(aborted, isTrue);
    });
  });

  test(
    'the openai-completions stream aborts its HTTP request on cancel',
    () async {
      final source = CancelTokenSource();
      http.BaseRequest? seen;
      final client = MockClient.streaming((request, bodyStream) async {
        seen = request;
        // Never answer: the token cancel must abort the client's send.
        final never = Completer<http.StreamedResponse>().future;
        final aborted = (request as http.Abortable).abortTrigger!;
        return Future.any<http.StreamedResponse>([
          never,
          aborted.then<http.StreamedResponse>(
            (_) => throw http.RequestAbortedException(request.url),
          ),
        ]);
      });
      const model = Model(
        id: 'aiin/aiin_flash',
        api: 'openai-completions',
        provider: 'openai',
        baseUrl: 'https://api.aiin.by/v1',
        contextWindow: 100000,
        maxTokens: 4096,
      );
      final stream = streamOpenAICompletions(
        model,
        Context(messages: [UserMessage.text('hi')]),
        OpenAICompletionsOptions(apiKey: 'sk-test', cancelToken: source.token),
        client,
      );
      final events = <AssistantMessageEvent>[];
      final done = Completer<void>();
      stream.listen(
        events.add,
        onDone: done.complete,
        onError: (Object _) {
          if (!done.isCompleted) done.complete();
        },
      );
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(seen, isNotNull);
      expect(seen, isA<http.Abortable>());
      source.cancel();
      await done.future.timeout(const Duration(seconds: 5));
      // The aborted terminal is an abort stop, never a plain success.
      final terminal = events.whereType<ErrorEvent>().last;
      expect(terminal.reason, StopReason.aborted);
    },
  );
}
