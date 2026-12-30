// gh-2875 Tier 0 — cupertino_http is the release-blocking crash fix.
//
// cupertino_http 2.4.0 aborts on iOS when an NSURLSession request is
// in flight while the FlutterSceneDelegate/FlutterEngine tears down:
// Thread 24 asserts in `DLRT_GetFfiCallbackMetadata` from
// `NSURLSession dataTask:didReceiveResponse` (upstream dart-lang/http#1894).
// The fix ships in cupertino_http 3.1.0; the audited target is 3.3.0.
//
// This guard pins the RESOLVED version: flutter_app/pubspec.lock must
// carry cupertino_http >= 3.1.0 and the manifest must request ^3.3.0.
// (RED recorded before the bump: the lock pinned 2.4.0 and the manifest
// requested ^2.0.2, so both asserts failed exactly at the version lines
// below.)
import 'dart:io';

import 'package:test/test.dart';

const appPubspecPath = 'flutter_app/pubspec.yaml';
const appLockPath = 'flutter_app/pubspec.lock';

/// Minimum version carrying the dart-lang/http#1894 teardown fix.
const crashFixFloor = [3, 1, 0];
/// The audited target version for this refresh.
const auditedTarget = '3.3.0';

List<int> _parseVersion(String v) =>
    v.split('.').map((s) => int.parse(s)).toList();

bool _atLeast(List<int> version, List<int> floor) {
  for (var i = 0; i < floor.length; i++) {
    if (i >= version.length) return false;
    if (version[i] != floor[i]) return version[i] > floor[i];
  }
  return true;
}

void main() {
  test(
    'flutter_app resolves cupertino_http >= 3.1.0 (dart-lang/http#1894 fix)',
    () {
      final lock = File(appLockPath).readAsStringSync();
      final marker = '  cupertino_http:';
      final start = lock.indexOf(marker);
      expect(start, isNot(-1), reason: 'cupertino_http missing from lock');
      final versionLine = lock
          .substring(start)
          .split('\n')
          .firstWhere((l) => l.trim().startsWith('version:'));
      final resolved = versionLine.split('"')[1];
      expect(
        _atLeast(_parseVersion(resolved), crashFixFloor),
        isTrue,
        reason:
            'cupertino_http $resolved lacks the #1894 teardown fix '
            '(>= 3.1.0 required; TestFlight SIGABRT in '
            'DLRT_GetFfiCallbackMetadata)',
      );
    },
  );

  test('flutter_app requests cupertino_http ^$auditedTarget', () {
    final pubspec = File(appPubspecPath).readAsStringSync();
    final line = pubspec
        .split('\n')
        .firstWhere((l) => l.trim().startsWith('cupertino_http:'));
    expect(line.trim(), 'cupertino_http: ^$auditedTarget');
  });
}
