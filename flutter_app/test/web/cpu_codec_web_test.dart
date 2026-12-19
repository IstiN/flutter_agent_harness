// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

@TestOn('browser')
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:fa/services/web_cpu/cpu_codec.dart';
import 'package:fa/services/web_cpu/cpu_worker.dart';
import 'package:fa/services/web_cpu/cpu_worker_platform.dart';
import 'package:flutter_test/flutter_test.dart';

final class _CountingWorker implements CpuWorker {
  _CountingWorker(this.delegate);

  final CpuWorker delegate;
  int invokes = 0;
  int disposals = 0;

  @override
  Future<Object?> invoke(
    String function,
    List<Object?> arguments, {
    required Duration timeout,
  }) {
    invokes++;
    return delegate.invoke(function, arguments, timeout: timeout);
  }

  @override
  Future<void> dispose() async {
    disposals++;
    await delegate.dispose();
  }
}

void main() {
  test(
    'browser adapter runs in a real Worker with byte/JSON parity and no detach',
    () async {
      const source = _testCpuSource;
      final workers = <_CountingWorker>[
        _CountingWorker(
          await createCpuWorker(
            const Duration(seconds: 10),
            readAsset: (path) async => source,
          ),
        ),
      ];
      final codec = WebCpuCodec(
        workerStarter: (timeout) async => workers.single,
        base64Threshold: 1,
        jsonThreshold: 1,
      );
      addTearDown(codec.dispose);
      final bytes = Uint8List.fromList(
        List.generate(4097, (index) => (index * 131 + 255) & 0xff),
      );
      final before = Uint8List.fromList(bytes);

      expect(bytes, isA<Uint8List>());
      final localCodec = WebCpuCodec(jsonThreshold: 1024 * 1024);
      addTearDown(localCodec.dispose);
      expect(
        await localCodec.encodeJson({'bytes': bytes}),
        jsonEncode({'bytes': base64Encode(bytes)}),
      );
      expect(
        await localCodec.encodeJson({'localRevision': 1, 'bytes': bytes}),
        jsonEncode({'localRevision': 1, 'bytes': base64Encode(bytes)}),
        reason: 'small Drive snapshots contain both integers and typed bytes',
      );
      expect(await codec.encodeBase64(bytes), base64Encode(before));
      expect(
        bytes,
        before,
        reason: 'structured clone must not detach the input',
      );
      expect(await codec.encodeBase64Batch([bytes, before]), [
        base64Encode(before),
        base64Encode(before),
      ]);
      expect(bytes, before);

      final value = {
        'largeInt': 9007199254740991,
        'integralDouble': 1.0,
        'negativeZero': -0.0,
        'exponent': 1e21,
        'unicode': 'é\u2028😀\ud800\n',
        'pending': [
          {'bytes': bytes},
        ],
      };
      final expected = jsonEncode({
        'largeInt': 9007199254740991,
        'integralDouble': 1.0,
        'negativeZero': -0.0,
        'exponent': 1e21,
        'unicode': 'é\u2028😀\ud800\n',
        'pending': [
          {'bytes': base64Encode(before)},
        ],
      });
      expect(await codec.encodeJson(value), expected);
      expect(bytes, before);
      expect(workers, hasLength(1), reason: 'startup is shared');
      expect(
        workers.single.invokes,
        3,
        reason: 'all large jobs reached the worker',
      );

      await codec.dispose();
      expect(workers.single.disposals, 1);
    },
  );
}

// The Flutter browser-test server does not serve arbitrary package assets.
// The adapter therefore injects this equivalent test source; the actual
// bundled web/fah_cpu_worker.js is executed by fah_cpu_worker_js_test.dart.
const _testCpuSource = r'''
(function (g) {
  function base64(value) {
    var bytes = value instanceof Uint8Array ? value : new Uint8Array(value);
    var binary = '';
    for (var offset = 0; offset < bytes.length; offset += 32768) {
      binary += String.fromCharCode.apply(null, bytes.subarray(offset, offset + 32768));
    }
    return btoa(binary);
  }
  function json(value) {
    if (value === null) return 'null';
    if (typeof value === 'boolean') return value ? 'true' : 'false';
    if (typeof value === 'string') return JSON.stringify(value);
    if (value.b instanceof Uint8Array) return JSON.stringify(base64(value.b));
    if (typeof value.n === 'string') return value.n;
    if (Array.isArray(value.l)) return '[' + value.l.map(json).join(',') + ']';
    if (Array.isArray(value.m)) {
      return '{' + value.m.map(function (entry) {
        return JSON.stringify(entry[0]) + ':' + json(entry[1]);
      }).join(',') + '}';
    }
    throw new TypeError('invalid JSON value');
  }
  g.__fahCpuBase64 = base64;
  g.__fahCpuBase64Batch = function (buffers) { return buffers.map(base64); };
  g.__fahCpuJson = json;
})(globalThis);
''';
