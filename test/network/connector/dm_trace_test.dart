import 'package:flutter_agent_harness/src/network/connector/dm_trace.dart';
import 'package:test/test.dart';

void main() {
  final fixed = DateTime.utc(2026, 12, 1, 14, 16, 59, 123);
  final trace = DmTrace(now: () => fixed);

  test('line carries ts, hop label, msgId and sorted-free k=v fields', () {
    final line = trace.line(
      DmHop.frameRx,
      msgId: 'ad7ddbe4-0bfb',
      fields: {'from': 'd06758af', 'session': '01a1ceda', 'ageMs': 59_000},
    );
    expect(
      line,
      '[dm-trace] 2026-12-01T14:16:59.123Z hop=frame_rx msgId=ad7ddbe4-0bfb '
      'from=d06758af session=01a1ceda ageMs=59000',
    );
  });

  test('null field values are skipped', () {
    final line = trace.line(
      DmHop.inboxPickup,
      msgId: 'x',
      fields: {'ageMs': null, 'path': 'inbox'},
    );
    expect(
      line,
      '[dm-trace] 2026-12-01T14:16:59.123Z hop=inbox_pickup '
      'msgId=x path=inbox',
    );
  });

  test('empty msgId omits the key (link-level hops)', () {
    final line = trace.line(
      DmHop.upstreamClose,
      msgId: '',
      fields: {'code': 4001, 'who': 'server'},
    );
    expect(line.contains('msgId='), isFalse);
    expect(line, contains('hop=upstream_close code=4001 who=server'));
  });

  test('whitespace in values is flattened to keep k=v parsing intact', () {
    final line = trace.line(
      DmHop.upstreamClose,
      msgId: '',
      fields: {'reason': 'duplicate device\nconnection'},
    );
    expect(line, contains('reason=duplicate_device_connection'));
  });

  test('ageMs is null for null or future stamps (clock skew)', () {
    expect(trace.ageMs(null), isNull);
    expect(trace.ageMs(fixed.add(const Duration(seconds: 1))), isNull);
    expect(
      trace.ageMs(fixed.subtract(const Duration(milliseconds: 59_000))),
      59_000,
    );
  });

  test('a sender-minted msgId cannot inject hop tokens (sanitized)', () {
    final line = trace.line(
      DmHop.frameRx,
      msgId: 'x hop=upstream_close who=client\n',
    );
    expect(line, contains('msgId=x_hop=upstream_close_who=client'));
    expect(RegExp(r'hop=frame_rx ').allMatches(line), hasLength(1));
  });

  test('every hop label is snake_case and unique', () {
    final labels = DmHop.values.map((h) => h.label).toList();
    expect(labels.toSet().length, labels.length);
    for (final label in labels) {
      expect(RegExp(r'^[a-z_]+$').hasMatch(label), isTrue, reason: label);
    }
  });
}
