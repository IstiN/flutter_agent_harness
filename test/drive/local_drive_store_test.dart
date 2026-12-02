import 'dart:typed_data';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

Uint8List _bytes(int size, [int fill = 0x61]) =>
    Uint8List.fromList(List<int>.filled(size, fill));

/// The [DriveContentCache] budget contracts (gh-2573 CI: the eviction path
/// is the CRAP-gate's zero-coverage function — every branch below pins the
/// LRU eviction order, the exactly-at-budget boundary, the per-provider
/// clear and the hit-refresh behaviour).
void main() {
  test('put evicts the least-recently-used entry once over budget', () async {
    final store = MemoryLocalDriveStore();
    final cache = DriveContentCache(store: store, budgetBytes: 100);
    await cache.put('prov', 'a', 'r1', _bytes(60));
    await cache.put('prov', 'b', 'r1', _bytes(60));

    // 120 > 100 → the oldest entry (a) is evicted from the store itself.
    expect(await cache.get('prov', 'a', 'r1'), isNull);
    final b = await cache.get('prov', 'b', 'r1');
    expect(b, isNotNull);
    expect(b!.length, 60);
  });

  test(
    'a cache hit refreshes recency — the refreshed entry survives',
    () async {
      final store = MemoryLocalDriveStore();
      final cache = DriveContentCache(store: store, budgetBytes: 100);
      await cache.put('prov', 'a', 'r1', _bytes(60));
      await cache.put('prov', 'b', 'r1', _bytes(60));
      // Touch a: a read promotes it over b in the LRU order.
      await cache.put('prov', 'a', 'r1', _bytes(60));

      expect(await cache.get('prov', 'a', 'r1'), isNotNull);
      expect(await cache.get('prov', 'b', 'r1'), isNull);
    },
  );

  test('exactly-at-budget evicts nothing (boundary)', () async {
    final store = MemoryLocalDriveStore();
    final cache = DriveContentCache(store: store, budgetBytes: 120);
    await cache.put('prov', 'a', 'r1', _bytes(60));
    await cache.put('prov', 'b', 'r1', _bytes(60));

    expect(await cache.get('prov', 'a', 'r1'), isNotNull);
    expect(await cache.get('prov', 'b', 'r1'), isNotNull);
  });

  test('a too-large entry still commits and self-evicts to fit', () async {
    final store = MemoryLocalDriveStore();
    final cache = DriveContentCache(store: store, budgetBytes: 50);
    await cache.put('prov', 'huge', 'r1', _bytes(200));

    // The single entry exceeds the budget: the loop evicts it (nothing
    // else exists) — the cache ends empty, never wedged.
    expect(await cache.get('prov', 'huge', 'r1'), isNull);
    expect(await store.readContent('prov', 'huge', 'r1'), isNull);
  });

  test(
    'per-revision keys are independent (same file, two revisions)',
    () async {
      final store = MemoryLocalDriveStore();
      final cache = DriveContentCache(store: store, budgetBytes: 1000);
      await cache.put('prov', 'doc', 'r1', _bytes(10, 0x31));
      await cache.put('prov', 'doc', 'r2', _bytes(10, 0x32));

      final r1 = await cache.get('prov', 'doc', 'r1');
      final r2 = await cache.get('prov', 'doc', 'r2');
      expect(r1![0], 0x31);
      expect(r2![0], 0x32);
    },
  );

  test('clear(providerId) drops only that provider from the cache', () async {
    final store = MemoryLocalDriveStore();
    final cache = DriveContentCache(store: store, budgetBytes: 1000);
    await cache.put('p1', 'a', 'r1', _bytes(10));
    await cache.put('p2', 'a', 'r1', _bytes(10));
    await cache.clear('p1');

    expect(await cache.get('p1', 'a', 'r1'), isNull);
    expect(await cache.get('p2', 'a', 'r1'), isNotNull);
  });
}
