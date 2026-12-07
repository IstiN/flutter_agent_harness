// OfficeReadinessCoordinator state-machine tests (gh-2653, UT-READY-1):
// pending/retrying/ready/unavailable, the 60 s per-attempt ceiling
// (injected short for tests), zero automatic retries, single-flight retry,
// and the stale-generation/dispose guards. Pure Dart — the fake Office
// context and a counting spy pin the semantics on the VM.
import 'dart:async';

import 'package:fa_office_agent/fa_office_agent.dart';
import 'package:test/test.dart';

/// Minimal [OfficeApi] spy that counts `onReady` invocations and hands the
/// test a completer per attempt — the coordinator's attempt bookkeeping is
/// observable without any Office.js surface.
final class _SpyOfficeApi implements OfficeApi {
  _SpyOfficeApi();

  final onReadyCalls = <Completer<void>>[];

  /// When non-null, every `onReady()` completes with this error after the
  /// test resolves the attempt's completer; null = waits for the completer.
  Object? Function()? failureAfterWait;

  @override
  OfficeHostId get host => OfficeHostId.outlook;

  @override
  bool get isReady => _readyFired;
  bool _readyFired = false;

  @override
  Future<void> onReady() {
    final completer = Completer<void>();
    onReadyCalls.add(completer);
    return completer.future.then((_) {
      final failure = failureAfterWait?.call();
      if (failure != null) {
        _readyFired = false;
        throw failure;
      }
      _readyFired = true;
    });
  }

  /// Resolves the oldest pending attempt.
  void completeAttempt() {
    for (final c in onReadyCalls.reversed) {
      if (!c.isCompleted) {
        c.complete();
        return;
      }
    }
  }

  /// Fails the oldest pending attempt.
  void failAttempt([Object? error]) {
    for (final c in onReadyCalls.reversed) {
      if (!c.isCompleted) {
        c.completeError(error ?? OfficeApiException('office_unavailable', 'x'));
        return;
      }
    }
  }

  @override
  MailItemSnapshot? get currentItem => throw UnimplementedError();

  @override
  Future<String> readItemBodyText() => throw UnimplementedError();

  @override
  Future<AttachmentContent> readAttachment(String name) =>
      throw UnimplementedError();

  @override
  Future<void> insertDraftBody(String text) => throw UnimplementedError();

  @override
  Stream<MailItemSnapshot?> get onItemChanged => const Stream.empty();
}

void main() {
  group('OfficeReadinessCoordinator', () {
    test(
      'starts pending and turns ready exactly once on onReady success',
      () async {
        final api = _SpyOfficeApi();
        final coordinator = OfficeReadinessCoordinator(api: api);
        expect(coordinator.state, OfficeReadinessState.pending);
        expect(coordinator.isReady, isFalse);

        coordinator.start();
        await Future<void>.delayed(Duration.zero);
        // One observation of the ONE boot handshake — zero extra attempts.
        expect(api.onReadyCalls.length, 1);

        api.completeAttempt();
        await Future<void>.delayed(Duration.zero);
        expect(coordinator.state, OfficeReadinessState.ready);
        expect(coordinator.isReady, isTrue);

        // Idempotent start: no further attempts after ready.
        coordinator.start();
        await Future<void>.delayed(Duration.zero);
        expect(api.onReadyCalls.length, 1);
      },
    );

    test('terminal failure enters unavailable; NO automatic retry', () async {
      final api = _SpyOfficeApi();
      final coordinator = OfficeReadinessCoordinator(api: api);
      coordinator.start();
      await Future<void>.delayed(Duration.zero);
      api.failAttempt();
      await Future<void>.delayed(Duration.zero);
      expect(coordinator.state, OfficeReadinessState.unavailable);
      expect(api.onReadyCalls.length, 1, reason: 'zero automatic retries');

      // The coordinator stays unavailable on its own — nothing polls.
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(api.onReadyCalls.length, 1);
      expect(coordinator.state, OfficeReadinessState.unavailable);
    });

    test(
      'explicit retry starts exactly ONE new attempt and can succeed',
      () async {
        final api = _SpyOfficeApi();
        final coordinator = OfficeReadinessCoordinator(api: api);
        coordinator.start();
        await Future<void>.delayed(Duration.zero);
        api.failAttempt();
        await Future<void>.delayed(Duration.zero);

        final started = coordinator.retry();
        expect(started, isTrue);
        expect(coordinator.state, OfficeReadinessState.retrying);
        await Future<void>.delayed(Duration.zero);
        expect(api.onReadyCalls.length, 2);

        // Double-click: a second gesture while one attempt is in flight is
        // refused — at most one attempt in flight, ever.
        expect(coordinator.retry(), isFalse);
        expect(api.onReadyCalls.length, 2);

        api.completeAttempt();
        await Future<void>.delayed(Duration.zero);
        expect(coordinator.state, OfficeReadinessState.ready);
      },
    );

    test('retry during the initial pending attempt is refused', () async {
      final api = _SpyOfficeApi();
      final coordinator = OfficeReadinessCoordinator(api: api);
      coordinator.start();
      await Future<void>.delayed(Duration.zero);
      expect(coordinator.retry(), isFalse);
      expect(api.onReadyCalls.length, 1);
    });

    test('retry from ready is refused (no duplicate family ever)', () async {
      final api = _SpyOfficeApi();
      final coordinator = OfficeReadinessCoordinator(api: api);
      coordinator.start();
      await Future<void>.delayed(Duration.zero);
      api.completeAttempt();
      await Future<void>.delayed(Duration.zero);
      expect(coordinator.retry(), isFalse);
      expect(api.onReadyCalls.length, 1);
    });

    test(
      '60 s per-attempt ceiling: a hung handshake goes unavailable',
      () async {
        final api = _SpyOfficeApi();
        final coordinator = OfficeReadinessCoordinator(
          api: api,
          attemptCeiling: const Duration(milliseconds: 5),
        );
        coordinator.start();
        // The spy attempt never completes — the ceiling must fire.
        await Future<void>.delayed(const Duration(milliseconds: 30));
        expect(coordinator.state, OfficeReadinessState.unavailable);
        expect(api.onReadyCalls.length, 1);
      },
    );

    test('stale completion after dispose does not transition', () async {
      final api = _SpyOfficeApi();
      final coordinator = OfficeReadinessCoordinator(api: api);
      coordinator.start();
      await Future<void>.delayed(Duration.zero);
      coordinator.dispose();
      api.completeAttempt();
      await Future<void>.delayed(Duration.zero);
      expect(
        coordinator.state,
        OfficeReadinessState.pending,
        reason: 'a disposed coordinator never transitions',
      );
    });

    test('state changes broadcast every transition in order', () async {
      final api = _SpyOfficeApi();
      final coordinator = OfficeReadinessCoordinator(api: api);
      final seen = <OfficeReadinessState>[];
      final sub = coordinator.changes.listen(seen.add);
      coordinator.start();
      await Future<void>.delayed(Duration.zero);
      api.failAttempt();
      await Future<void>.delayed(Duration.zero);
      coordinator.retry();
      await Future<void>.delayed(Duration.zero);
      api.completeAttempt();
      await Future<void>.delayed(Duration.zero);
      expect(seen, [
        OfficeReadinessState.unavailable,
        OfficeReadinessState.retrying,
        OfficeReadinessState.ready,
      ]);
      await sub.cancel();
    });

    group('attemptsStarted (gh-2680 diagnostics)', () {
      test(
        'starts at zero and counts exactly one attempt per start()',
        () async {
          final api = _SpyOfficeApi();
          final coordinator = OfficeReadinessCoordinator(api: api);
          expect(coordinator.attemptsStarted, 0);
          coordinator.start();
          await Future<void>.delayed(Duration.zero);
          expect(coordinator.attemptsStarted, 1);
          // Idempotent start never opens a second attempt.
          coordinator.start();
          await Future<void>.delayed(Duration.zero);
          expect(coordinator.attemptsStarted, 1);
        },
      );

      test('a refused retry (in-flight or ready) counts nothing', () async {
        final api = _SpyOfficeApi();
        final coordinator = OfficeReadinessCoordinator(api: api);
        coordinator.start();
        await Future<void>.delayed(Duration.zero);
        expect(coordinator.retry(), isFalse, reason: 'pending is in-flight');
        expect(coordinator.attemptsStarted, 1);
        api.completeAttempt();
        await Future<void>.delayed(Duration.zero);
        expect(coordinator.retry(), isFalse, reason: 'ready never retries');
        expect(coordinator.attemptsStarted, 1);
      });

      test('an accepted retry counts exactly one new attempt', () async {
        final api = _SpyOfficeApi();
        final coordinator = OfficeReadinessCoordinator(api: api);
        coordinator.start();
        await Future<void>.delayed(Duration.zero);
        api.failAttempt();
        await Future<void>.delayed(Duration.zero);
        expect(coordinator.retry(), isTrue);
        await Future<void>.delayed(Duration.zero);
        expect(coordinator.attemptsStarted, 2);
        // Double-click while the retry attempt is in flight: refused, no count.
        expect(coordinator.retry(), isFalse);
        expect(coordinator.attemptsStarted, 2);
      });

      test(
        'the counter is content-free — counts only, no errors or args',
        () async {
          final api = _SpyOfficeApi();
          final coordinator = OfficeReadinessCoordinator(api: api);
          coordinator.start();
          await Future<void>.delayed(Duration.zero);
          api.failAttempt(OfficeApiException('office_unavailable', 'x'));
          await Future<void>.delayed(Duration.zero);
          coordinator.retry();
          await Future<void>.delayed(Duration.zero);
          expect(coordinator.attemptsStarted, 2);
          expect(coordinator.state, OfficeReadinessState.retrying);
        },
      );
    });

    test(
      'per-bridge memoization: forApi returns the SAME coordinator',
      () async {
        final api = FakeOfficeContext();
        expect(
          identical(
            OfficeReadinessCoordinator.forApi(api),
            OfficeReadinessCoordinator.forApi(api),
          ),
          isTrue,
        );
      },
    );

    test('observes the SAME memoized handshake the boot started', () async {
      // The boot path (issue #202) starts api.onReady() before the service
      // exists; the coordinator's start() must ride the same handshake.
      final api = FakeOfficeContext();
      final bootHandshake = api.onReady();
      final coordinator = OfficeReadinessCoordinator(api: api);
      coordinator.start();
      api.ready.fire();
      await bootHandshake;
      await Future<void>.delayed(Duration.zero);
      expect(coordinator.state, OfficeReadinessState.ready);
    });
  });
}
