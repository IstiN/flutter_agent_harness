import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

void main() {
  DriveItemMeta item(int index) => DriveItemMeta(
    id: 'id-$index',
    path: '/sessions/$index.jsonl',
    name: '$index.jsonl',
    isFolder: false,
    size: 1,
    revision: 'r1',
  );

  test('walks short and full pages without truncating the listing', () async {
    final all = [for (var i = 0; i < 150; i++) item(i)];
    var calls = 0;
    final result = await listDrivePages((offset, pageSize) async {
      calls++;
      final page = all.skip(offset).take(pageSize).toList();
      return DriveListResult(
        items: page,
        hasMore: offset + page.length < all.length,
      );
    });
    expect(result, hasLength(150));
    expect(calls, 2);
  });

  test('requireHasMore stops after a full page marked as the last', () async {
    final result = await listDrivePages(
      (offset, pageSize) async =>
          DriveListResult(items: [for (var i = 0; i < 100; i++) item(i)]),
      requireHasMore: true,
    );
    expect(result, hasLength(100));
  });

  test('a misbehaving backend stops at the hard page cap', () async {
    var calls = 0;
    final result = await listDrivePages((offset, pageSize) async {
      calls++;
      return DriveListResult(
        items: [for (var i = 0; i < 100; i++) item(offset * 100 + i)],
        hasMore: true,
      );
    }, requireHasMore: true);
    expect(calls, 200);
    expect(result, hasLength(20000));
  });
}
