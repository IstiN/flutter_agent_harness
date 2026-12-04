import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

void main() {
  group('isTransientNetworkError', () {
    AssistantMessage errorMsg(String text) => AssistantMessage(
      content: const [],
      api: 'test-api',
      provider: 'test-provider',
      model: 'test-model',
      usage: Usage.zero,
      stopReason: StopReason.error,
      errorMessage: text,
      timestamp: DateTime.utc(2026),
    );

    test('matches the socket-level wordings', () {
      expect(
        isTransientNetworkError(
          errorMsg('SocketException: Connection reset by peer'),
        ),
        isTrue,
      );
      expect(isTransientNetworkError(errorMsg('Connection refused')), isTrue);
      expect(
        isTransientNetworkError(errorMsg('Network is unreachable')),
        isTrue,
      );
      expect(isTransientNetworkError(errorMsg('Connection timed out')), isTrue);
      expect(isTransientNetworkError(errorMsg('Broken pipe')), isTrue);
    });

    test('rejects non-transient failures', () {
      expect(isTransientNetworkError(errorMsg('401 unauthorized')), isFalse);
      expect(isTransientNetworkError(errorMsg('429 rate limit')), isFalse);
      expect(
        isTransientNetworkError(errorMsg('context length exceeded')),
        isFalse,
      );
      // A bad certificate never heals in 5 seconds.
      expect(
        isTransientNetworkError(
          errorMsg('HandshakeException: certificate verify failed'),
        ),
        isFalse,
      );
      // The idle watchdog's wording is not a socket error.
      expect(
        isTransientNetworkError(
          errorMsg(
            'no events from the endpoint for 300s (stream idle timeout)',
          ),
        ),
        isFalse,
      );
    });

    test('a cut stream (no finish_reason) is transport (issue #312)', () {
      expect(
        isTransientNetworkError(
          errorMsg(
            'stream ended without finish_reason — the reply may be truncated',
          ),
        ),
        isTrue,
      );
    });

    test('budget/spending exhaustion is never transient (issue #926)', () {
      expect(
        isTransientNetworkError(
          errorMsg(
            '403: CodeMie monthly budget limit reached (\$150.08 / \$150.00)',
          ),
        ),
        isFalse,
      );
      // A gateway-wrapped budget error quotes transport words — the budget
      // check must win, or the wrapper re-arms the loop the issue reports.
      expect(
        isTransientNetworkError(
          errorMsg(
            '500: Internal network failure — spending limit reached, '
            'please try again later',
          ),
        ),
        isFalse,
      );
    });
  });

  group('net_retry record vocabulary (gh-2476)', () {
    test('the HTTP status head parses from anywhere in the reason — the '
        'watchdog replay story prefixes the provider line', () {
      expect(netRetryStatusFromReason('502: upstream exploded'), 502);
      expect(
        netRetryStatusFromReason(
          'run-idle watchdog replay of zero-byte request '
          '(idle window 300s from provider.connect_timeout): '
          '502: upstream exploded',
        ),
        502,
        reason:
            'a start-anchored match loses the status exactly on the '
            'replays where it matters most',
      );
      expect(
        netRetryStatusFromReason('SocketException: Connection reset by peer'),
        isNull,
      );
    });
  });
}
