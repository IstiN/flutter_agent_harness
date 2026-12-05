import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

void main() {
  // gh-2631 R5.1 (carried fix, thread PRRT_…384L): legacy (pre-lazy)
  // snapshots decode `contentLocal=true` with no `lastHydratedAt`. Without a
  // backfill the evictable getter — which requires lastHydratedAt — would
  // make every pre-upgrade row permanently non-evictable, so cache-pressure
  // eviction (evictToBudget) would never apply to content synced before the
  // lazy upgrade. The last sync is the best known hydration proxy.
  test('UT-LEGACY-BACKFILL-1: a legacy row backfills lastHydratedAt from '
      'lastSyncedAt and becomes evictable', () {
    final legacy = DriveFileState.fromJson({
      'collisionKey': '/drive/sessions/report.md',
      'localRevision': 3,
      'localSha256': 'a' * 64,
      'remoteRevision': 'r9',
      'remoteSha256': 'b' * 64,
      'status': DriveSyncStatus.synced.name,
      'dirty': false,
      'lastSyncedAt': '2026-01-01T10:00:00.000Z',
      // No contentLocal key: legacy rows default true (bytes on device).
      // No lastHydratedAt key: the pre-lazy schema.
    });
    expect(legacy.contentLocal, isTrue);
    expect(legacy.lastHydratedAt, DateTime.utc(2026, 1, 1, 10));
    expect(
      legacy.evictable,
      isTrue,
      reason:
          'eviction must apply to '
          'pre-lazy content once the budget pressure arrives',
    );
  });

  test(
    'UT-LEGACY-BACKFILL-2: an explicit lastHydratedAt is never overwritten',
    () {
      final explicit = DriveFileState.fromJson({
        'collisionKey': '/drive/memory/notes.md',
        'localRevision': 1,
        'status': DriveSyncStatus.synced.name,
        'dirty': false,
        'lastSyncedAt': '2026-01-01T10:00:00.000Z',
        'lastHydratedAt': '2026-02-02T12:30:00.000Z',
      });
      expect(explicit.lastHydratedAt, DateTime.utc(2026, 2, 2, 12, 30));
    },
  );

  test(
    'UT-LEGACY-BACKFILL-3: a placeholder row (contentLocal=false) without '
    'any timestamp decodes with null lastHydratedAt and stays non-evictable',
    () {
      final placeholder = DriveFileState.fromJson({
        'collisionKey': '/drive/apps/tool.md',
        'localRevision': 0,
        'status': DriveSyncStatus.cloudOnly.name,
        'dirty': false,
        'contentLocal': false,
      });
      expect(placeholder.lastHydratedAt, isNull);
      expect(placeholder.evictable, isFalse);
    },
  );

  test('UT-LEGACY-BACKFILL-4: round-trip keeps the backfilled stamp', () {
    final legacy = DriveFileState.fromJson({
      'collisionKey': '/drive/sessions/report.md',
      'localRevision': 3,
      'status': DriveSyncStatus.synced.name,
      'dirty': false,
      'lastSyncedAt': '2026-01-01T10:00:00.000Z',
    });
    final round = DriveFileState.fromJson(legacy.toJson());
    expect(round.lastHydratedAt, legacy.lastHydratedAt);
    expect(round.lastSyncedAt, legacy.lastSyncedAt);
  });
}
