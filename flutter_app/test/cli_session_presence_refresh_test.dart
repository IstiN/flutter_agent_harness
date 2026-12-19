import 'package:fa/services/cli_session_presence.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

final class _FakePresenceStore implements SessionPresenceStore {
  Map<String, SessionPresence> data = {};
  Object? error;
  int listCalls = 0;

  @override
  Future<void> register(String sessionId, {int? pid, String? host}) async {}

  @override
  Future<void> touch(String sessionId) async {}

  @override
  Future<void> unregister(String sessionId) async {}

  @override
  Future<Map<String, SessionPresence>> list() async {
    listCalls++;
    if (error != null) throw error!;
    return data;
  }
}

SessionPresence _presence(String id) => SessionPresence(
  sessionId: id,
  startedAt: '2026-01-01T00:00:00.000Z',
  touchedAt: '2026-01-01T00:00:01.000Z',
);

void main() {
  test('refresh notifies on changes and keeps last snapshot on failure', () async {
    final store = _FakePresenceStore();
    final service = CliSessionPresence.forTest(store);
    addTearDown(service.dispose);
    await Future<void>.delayed(Duration.zero);
    expect(service.live, isEmpty);

    var notifications = 0;
    service.addListener(() => notifications++);
    store.data = {'a': _presence('a')};
    await service.refreshForTest();
    expect(service.isLive('a'), isTrue);
    expect(notifications, 1);

    // Same key set: the snapshot is unchanged and no notification fires.
    store.data = {'a': _presence('a')};
    await service.refreshForTest();
    expect(notifications, 1);

    // A failing store keeps the last snapshot and never throws.
    store.error = StateError('boom');
    await service.refreshForTest();
    expect(service.isLive('a'), isTrue);

    store.error = null;
    store.data = {'a': _presence('a'), 'b': _presence('b')};
    await service.refreshForTest();
    expect(service.isLive('b'), isTrue);
    expect(notifications, 2);
  });
}
