import 'dart:typed_data';

import 'package:flutter_agent_harness/src/runtime/runtime_protocol.dart';
import 'package:test/test.dart';

void main() {
  RuntimeMessage roundTrip(RuntimeMessage message) =>
      RuntimeMessage.fromMap(message.toMap());

  test('request round-trips, including byte payloads', () {
    final bytes = Uint8List.fromList([1, 2, 3, 250]);
    final decoded =
        roundTrip(
              RuntimeRequest(
                id: 7,
                method: 'drive.enqueueUpload',
                params: {'path': '/drive/a.txt', 'bytes': bytes},
              ),
            )
            as RuntimeRequest;
    expect(decoded.id, 7);
    expect(decoded.method, 'drive.enqueueUpload');
    expect(decoded.params['path'], '/drive/a.txt');
    expect(decoded.params['bytes'], bytes);
  });

  test('responses round-trip success and typed failure', () {
    final ok =
        roundTrip(const RuntimeResponse.ok(id: 1, result: {'revision': 3}))
            as RuntimeResponse;
    expect(ok.isOk, isTrue);
    expect(ok.result['revision'], 3);

    final failed =
        roundTrip(
              const RuntimeResponse.failure(
                id: 2,
                error: RuntimeError(
                  code: 'transient',
                  message: 'offline',
                  details: {'status': 503},
                ),
              ),
            )
            as RuntimeResponse;
    expect(failed.isOk, isFalse);
    expect(failed.error!.code, 'transient');
    expect(failed.error!.details!['status'], 503);
  });

  test('events and host calls round-trip for every host service', () {
    final event =
        roundTrip(
              const RuntimeEvent(
                topic: 'drive.snapshotChanged',
                data: {'scopeKey': 'm'},
              ),
            )
            as RuntimeEvent;
    expect(event.topic, 'drive.snapshotChanged');
    expect(event.data['scopeKey'], 'm');

    for (final service in RuntimeHostService.values) {
      final call =
          roundTrip(
                RuntimeHostCall(
                  id: 9,
                  service: service,
                  method: 'call',
                  args: {'x': 1},
                ),
              )
              as RuntimeHostCall;
      expect(call.service, service);
      expect(call.method, 'call');
      expect(call.args['x'], 1);
    }

    final result =
        roundTrip(
              const RuntimeHostResult.failure(
                id: 4,
                error: RuntimeError(code: 'unsupported', message: 'nope'),
              ),
            )
            as RuntimeHostResult;
    expect(result.error!.code, 'unsupported');
  });

  test('unknown versions and kinds are rejected', () {
    expect(
      () => RuntimeMessage.fromMap({'v': 99, 'kind': 'request', 'id': 1}),
      throwsFormatException,
    );
    expect(
      () => RuntimeMessage.fromMap({'v': 1, 'kind': 'nope', 'id': 1}),
      throwsFormatException,
    );
  });
}
