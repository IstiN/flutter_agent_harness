// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

// gh-2719 bridge-contract tests (UT-bridge-conditional-export): the
// platform bridge resolves to the stub on the VM, every in-repo
// implementation declares the A1 member, the removed write-back member
// stays gone (the bridge is read-only in the storage sense), and the
// shared access-token parser tolerates the shared_preferences quoting
// while rejecting unusable answers.

import 'dart:convert';

import 'dart:io';

import 'package:fa/boot/host_session_bridge.dart';
import 'package:flutter_test/flutter_test.dart';

final _now = DateTime.utc(2026, 6, 1, 12);

String base64UrlOf(Object o) => _encode(o);
String _encode(Object o) {
  // dart:convert without polluting other helpers.
  return base64UrlEncodeUtf8(o.toString());
}

String base64UrlEncodeUtf8(String s) {
  final bytes = utf8Bytes(s);
  return base64UrlNoPad(bytes);
}

List<int> utf8Bytes(String s) => s.codeUnits;

String base64UrlNoPad(List<int> bytes) {
  const alphabet =
      'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_';
  final out = StringBuffer();
  for (var i = 0; i < bytes.length; i += 3) {
    final b0 = bytes[i];
    final b1 = i + 1 < bytes.length ? bytes[i + 1] : null;
    final b2 = i + 2 < bytes.length ? bytes[i + 2] : null;
    out.write(alphabet[b0 >> 2]);
    out.write(alphabet[((b0 & 3) << 4) | ((b1 ?? 0) >> 4)]);
    if (b1 == null) break;
    out.write(alphabet[((b1 & 15) << 2) | ((b2 ?? 0) >> 6)]);
    if (b2 == null) break;
    out.write(alphabet[b2 & 63]);
  }
  return out.toString();
}

String jwtValue({DateTime? expiresAt}) {
  final exp =
      (expiresAt ?? _now.add(const Duration(hours: 1))).millisecondsSinceEpoch ~/
      1000;
  String part(Object o) =>
      base64Url.encode(utf8.encode(jsonEncode(o))).replaceAll('=', '');
  return '${part({'alg': 'HS256'})}.${part({'exp': exp})}.sig';
}

void main() {
  group('platform bridge resolution (conditional export)', () {
    test('the VM (no dart:html) resolves to the stub: fresh answers null',
        () async {
      expect(await platformHostSessionBridge.freshAccessToken('k'), isNull);
      expect(platformHostSessionBridge.read('k'), isNull);
    });
  });

  group('HostSessionBridge is read-only in the storage sense (gh-2719)', () {
    test('no implementation declares the removed write member', () {
      for (final path in [
        'lib/boot/host_session_bridge.dart',
        'lib/boot/host_session_bridge_stub.dart',
        'lib/boot/host_session_bridge_web.dart',
      ]) {
        final source = File(path).readAsStringSync();
        expect(source.contains('void write('), isFalse,
            reason: '$path must not declare the removed write member');
        expect(source.contains('freshAccessToken'), isTrue,
            reason: '$path must declare the A1 member (AC7)');
      }
    });
  });

  group('parseHostAccessToken', () {
    test('accepts a raw, unexpired stored JWT and decodes its exp', () {
      final token = parseHostAccessToken(
        jwtValue(),
        now: _now,
      );
      expect(token, isNotNull);
      expect(token!.expiresAt, _now.add(const Duration(hours: 1)));
    });

    test('accepts the shared_preferences quoted form', () {
      final token = parseHostAccessToken(
        '"${jwtValue()}"',
        now: _now,
      );
      expect(token, isNotNull);
    });

    test('answers null for an expired stored token (the host has not '
        'rotated yet)', () {
      expect(
        parseHostAccessToken(
          jwtValue(expiresAt: _now.subtract(const Duration(seconds: 1))),
          now: _now,
        ),
        isNull,
      );
    });

    test('answers null for garbage / missing exp / empty values', () {
      expect(parseHostAccessToken(null, now: _now), isNull);
      expect(parseHostAccessToken('', now: _now), isNull);
      expect(parseHostAccessToken('not-a-jwt', now: _now), isNull);
      expect(
        parseHostAccessToken(
          '"e30.${base64Url.encode(utf8.encode(jsonEncode({'sub': 'u'}))).replaceAll('=', '')}.sig"',
          now: _now,
        ),
        isNull,
        reason: 'a JWT without a numeric exp is unusable',
      );
    });
  });
}
