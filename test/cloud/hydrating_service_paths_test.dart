import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

/// Per-DEVICE state must stay local: every boot rewrites the device's last
/// active session and host connection, so syncing them manufactured a
/// conflict on each device without the owner touching anything
/// («Conflict — choose a version», count 2 in a fresh incognito window).
void main() {
  test('device-local files never enter the mount', () {
    expect(HydratingEnv.isServicePath('last_active_session.json'), isTrue);
    expect(HydratingEnv.isServicePath('last_connection.json'), isTrue);
    expect(
      HydratingEnv.isServicePath('sessions/x/last_active_session.json'),
      isTrue,
    );
    expect(HydratingEnv.isServicePath('sessions/x/.heartbeat'), isTrue);
    expect(HydratingEnv.isServicePath('sessions/.presence/x.json'), isTrue);
    expect(HydratingEnv.isServicePath('sessions/x.owner.lease.json'), isFalse);
  });

  test('workspace content still syncs', () {
    expect(HydratingEnv.isServicePath('sessions/a.jsonl'), isFalse);
    expect(HydratingEnv.isServicePath('chats/1.json'), isFalse);
    expect(HydratingEnv.isServicePath('progress/hello.md'), isFalse);
  });

  test('harness bookkeeping stays local', () {
    expect(HydratingEnv.isServicePath('.fah/state/x.json'), isTrue);
    expect(HydratingEnv.isServicePath('logs/app.log'), isTrue);
    expect(HydratingEnv.isServicePath('sessions/.listing-index.json'), isTrue);
  });
}
