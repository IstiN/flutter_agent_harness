// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('bundled worker asset has exact Base64/JSON parity', () async {
    final source = File('web/fah_cpu_worker.js').readAsStringSync();
    final bytes = List<int>.generate(4097, (i) => (i * 131 + 255) & 0xff);
    const unicode = 'é\u2028😀\ud800\n';
    final wire = {
      'm': [
        [
          'largeInt',
          {'n': '9007199254740993'},
        ],
        [
          'integralDouble',
          {'n': '1.0'},
        ],
        [
          'negativeZero',
          {'n': '-0.0'},
        ],
        ['unicode', unicode],
        [
          'pending',
          {
            'l': [
              {
                'm': [
                  [
                    'bytes',
                    {'b': bytes},
                  ],
                ],
              },
            ],
          },
        ],
      ],
    };
    final script =
        '''
$source
const input = Uint8Array.from(${jsonEncode(bytes)});
const wire = ${jsonEncode(wire)};
(function revive(value) {
  if (!value || typeof value !== 'object') return;
  if (Array.isArray(value.b)) value.b = Uint8Array.from(value.b);
  if (Array.isArray(value.l)) value.l.forEach(revive);
  if (Array.isArray(value.m)) value.m.forEach((entry) => revive(entry[1]));
})(wire);
const output = {
  base64: globalThis.__fahCpuBase64(input),
  batch: globalThis.__fahCpuBase64Batch([input, input]),
  json: globalThis.__fahCpuJson(wire),
  input: Array.from(input),
};
process.stdout.write(JSON.stringify(output));
''';
    final result = await Process.run('node', ['-e', script]);
    expect(result.stderr, isEmpty);
    expect(result.exitCode, 0);
    final actual = (jsonDecode(result.stdout as String) as Map)
        .cast<String, Object?>();
    final expectedJson = jsonEncode({
      'largeInt': 9007199254740993,
      'integralDouble': 1.0,
      'negativeZero': -0.0,
      'unicode': unicode,
      'pending': [
        {'bytes': base64Encode(bytes)},
      ],
    });

    expect(actual['base64'], base64Encode(bytes));
    expect(actual['batch'], [base64Encode(bytes), base64Encode(bytes)]);
    expect(actual['json'], expectedJson);
    expect(
      actual['input'],
      bytes,
      reason: 'worker must not mutate caller bytes',
    );
  });
}
