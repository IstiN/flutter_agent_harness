// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:flutter_agent_harness/src/logging/log_level.dart';
import 'package:test/test.dart';

/// Stability pins for the persisted `LogLevel.value` keyword
/// (crap4dart enum_name_contract): config files (`--log-level`), log
/// lines and settings echo contract on `.value`, so the strings must
/// never drift from what has always been written (the historical
/// `.name` output).
void main() {
  group('LogLevel.value stability (enum_name_contract)', () {
    test('every level pins its persisted keyword byte-identical', () {
      const expected = <LogLevel, String>{
        LogLevel.off: 'off',
        LogLevel.error: 'error',
        LogLevel.warn: 'warn',
        LogLevel.info: 'info',
        LogLevel.debug: 'debug',
        LogLevel.trace: 'trace',
      };
      for (final level in LogLevel.values) {
        expect(level.value, expected[level], reason: '$level');
        // The identifier must stay aligned with the persisted keyword —
        // if a rename is ever wanted, the value string must NOT follow.
        expect(level.name, expected[level], reason: '$level');
      }
    });

    test('parse round-trips every persisted keyword', () {
      for (final level in LogLevel.values) {
        expect(LogLevel.parse(level.value, label: 't'), level);
        expect(LogLevel.parse(level.value.toUpperCase(), label: 't'), level);
      }
    });
  });
}
