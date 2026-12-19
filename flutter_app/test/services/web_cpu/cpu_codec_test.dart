// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:fa/services/web_cpu/cpu_codec.dart';
import 'package:fa/services/web_cpu/cpu_worker.dart';
import 'package:flutter_test/flutter_test.dart';

typedef _Invoke =
    Future<Object?> Function(String function, List<Object?> arguments);

final class _FakeWorker implements CpuWorker {
  _FakeWorker(this.onInvoke);

  final _Invoke onInvoke;
  int invokeCount = 0;
  int disposeCount = 0;

  @override
  Future<Object?> invoke(
    String function,
    List<Object?> arguments, {
    required Duration timeout,
  }) {
    invokeCount++;
    return onInvoke(function, arguments).timeout(timeout);
  }

  @override
  Future<void> dispose() async {
    disposeCount++;
  }
}

void main() {
  test(
    'small Base64/JSON payloads stay local without starting a worker',
    () async {
      var starts = 0;
      final codec = WebCpuCodec(
        workerStarter: (timeout) async {
          starts++;
          throw StateError('must not start');
        },
        base64Threshold: 8,
        jsonThreshold: 128,
      );
      final bytes = Uint8List.fromList([0, 1, 2, 255]);
      final original = Uint8List.fromList(bytes);

      expect(await codec.encodeBase64(bytes), base64Encode(bytes));
      expect(await codec.encodeBase64Batch([bytes]), [base64Encode(bytes)]);
      expect(await codec.encodeJson({'small': true}), '{"small":true}');
      expect(starts, 0);
      expect(bytes, original);
      await codec.dispose();
    },
  );

  test(
    'concurrent requests retain their own results when replies reverse',
    () async {
      final replies = <int, Completer<Object?>>{};
      late _FakeWorker worker;
      var starts = 0;
      final codec = WebCpuCodec(
        workerStarter: (timeout) async {
          starts++;
          return worker;
        },
        base64Threshold: 1,
      );
      worker = _FakeWorker((function, arguments) {
        final bytes = arguments.single as Uint8List;
        return (replies[bytes.first] = Completer<Object?>()).future;
      });

      final first = codec.encodeBase64(Uint8List.fromList([1, 2, 3]));
      final second = codec.encodeBase64(Uint8List.fromList([2, 3, 4]));
      await pumpEventQueue();
      expect(replies.keys, [1, 2]);
      expect(starts, 1, reason: 'startup is shared by concurrent jobs');

      replies[2]!.complete(base64Encode([2, 3, 4]));
      expect(await second, base64Encode([2, 3, 4]));
      replies[1]!.complete(base64Encode([1, 2, 3]));
      expect(await first, base64Encode([1, 2, 3]));
      await codec.dispose();
      expect(worker.disposeCount, 1);
    },
  );

  test('batch Base64 is byte-exact and never changes caller bytes', () async {
    late _FakeWorker worker;
    final codec = WebCpuCodec(
      workerStarter: (timeout) async => worker,
      base64Threshold: 1,
    );
    worker = _FakeWorker((function, arguments) async {
      expect(function, '__fahCpuBase64Batch');
      final buffers = (arguments.single as List).cast<Uint8List>();
      return [for (final bytes in buffers) base64Encode(bytes)];
    });
    final buffers = [
      Uint8List.fromList([0, 255, 17]),
      Uint8List.fromList(List.generate(257, (i) => i % 256)),
    ];
    final before = [for (final bytes in buffers) Uint8List.fromList(bytes)];

    expect(await codec.encodeBase64Batch(buffers), [
      for (final bytes in buffers) base64Encode(bytes),
    ]);
    for (var i = 0; i < buffers.length; i++) {
      expect(buffers[i], before[i]);
    }
    await codec.dispose();
  });

  test(
    'worker JSON preserves Dart number lexemes and string escaping',
    () async {
      late _FakeWorker worker;
      final codec = WebCpuCodec(
        workerStarter: (timeout) async => worker,
        jsonThreshold: 1,
      );
      worker = _FakeWorker((function, arguments) async {
        expect(function, '__fahCpuJson');
        return _jsonFromWire(arguments.single);
      });
      final value = {
        'largeInt': 9007199254740993,
        'integralDouble': 1.0,
        'negativeZero': -0.0,
        'exponent': 1e21,
        'unicode': 'é\u2028😀\ud800\n',
        'list': [true, null, '</script>'],
      };

      expect(await codec.encodeJson(value), jsonEncode(value));
      await codec.dispose();
    },
  );

  test(
    'typed JSON bytes have identical Base64 locally and in worker',
    () async {
      late _FakeWorker worker;
      final codec = WebCpuCodec(
        workerStarter: (timeout) async => worker,
        jsonThreshold: 1,
      );
      worker = _FakeWorker((function, arguments) async {
        return _jsonFromWire(arguments.single);
      });
      final bytes = Uint8List.fromList([0, 255, 1, 2, 253]);
      final value = {
        'localRevision': 1,
        'pending': [
          {'bytes': bytes},
        ],
      };

      expect(
        await codec.encodeJson(value),
        jsonEncode({
          'localRevision': 1,
          'pending': [
            {'bytes': base64Encode(bytes)},
          ],
        }),
      );
      final localCodec = WebCpuCodec(jsonThreshold: 1024);
      expect(
        await localCodec.encodeJson(value),
        jsonEncode({
          'localRevision': 1,
          'pending': [
            {'bytes': base64Encode(bytes)},
          ],
        }),
      );
      await codec.dispose();
      await localCodec.dispose();
    },
  );

  test('worker error falls back exactly once then stays local', () async {
    late _FakeWorker worker;
    var starts = 0;
    final codec = WebCpuCodec(
      workerStarter: (timeout) async {
        starts++;
        return worker;
      },
      base64Threshold: 1,
    );
    worker = _FakeWorker(
      (function, arguments) async => throw StateError('broken worker'),
    );
    final bytes = Uint8List.fromList(List.generate(128, (i) => i));

    expect(await codec.encodeBase64(bytes), base64Encode(bytes));
    expect(await codec.encodeBase64(bytes), base64Encode(bytes));
    expect(starts, 1);
    expect(worker.invokeCount, 1);
    expect(worker.disposeCount, 1);
  });

  test('timeout falls back locally and terminates the wedged worker', () async {
    late _FakeWorker worker;
    final codec = WebCpuCodec(
      workerStarter: (timeout) async => worker,
      workerTimeout: const Duration(milliseconds: 5),
      base64Threshold: 1,
    );
    worker = _FakeWorker((function, arguments) => Completer<Object?>().future);
    final bytes = Uint8List.fromList([9, 8, 7]);

    expect(await codec.encodeBase64(bytes), base64Encode(bytes));
    expect(worker.disposeCount, 1);
  });

  test(
    'unsupported worker startup uses deterministic local encoding',
    () async {
      final codec = WebCpuCodec(
        workerStarter: (timeout) async =>
            throw UnsupportedError('Worker unsupported'),
        base64Threshold: 1,
        jsonThreshold: 1,
      );
      final bytes = Uint8List.fromList([1, 3, 3, 7]);

      expect(await codec.encodeBase64(bytes), base64Encode(bytes));
      expect(await codec.encodeJson({'ok': true}), '{"ok":true}');
      await codec.dispose();
    },
  );

  test(
    'zero idle lifetime disposes and later recreates a clean worker',
    () async {
      final workers = <_FakeWorker>[];
      final codec = WebCpuCodec(
        workerStarter: (timeout) async {
          late _FakeWorker worker;
          worker = _FakeWorker((function, arguments) async {
            final bytes = arguments.single as Uint8List;
            return base64Encode(bytes);
          });
          workers.add(worker);
          return worker;
        },
        workerIdleTimeout: Duration.zero,
        base64Threshold: 1,
      );

      expect(await codec.encodeBase64(Uint8List.fromList([1])), 'AQ==');
      await pumpEventQueue();
      expect(await codec.encodeBase64(Uint8List.fromList([2])), 'Ag==');
      await pumpEventQueue();
      expect(workers, hasLength(2));
      expect(workers.map((worker) => worker.disposeCount), [1, 1]);
      await codec.dispose();
    },
  );
}

String _jsonFromWire(Object? value) {
  if (value == null) return 'null';
  if (value is bool || value is String) return jsonEncode(value);
  final map = value as Map;
  if (map.containsKey('b')) {
    return jsonEncode(base64Encode(map['b']! as Uint8List));
  }
  if (map.containsKey('n')) return map['n']! as String;
  if (map.containsKey('l')) {
    return '[${(map['l']! as List).map(_jsonFromWire).join(',')}]';
  }
  return '{${(map['m']! as List).map((entry) {
    final pair = entry as List;
    return '${jsonEncode(pair[0])}:${_jsonFromWire(pair[1])}';
  }).join(',')}}';
}
