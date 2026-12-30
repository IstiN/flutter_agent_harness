// gh-2878 (fork sync phase 2): vendor/dart_tui tracks IstiN/dart_tui —
// the fork that carries the local Flutter-agent patches (keyboard
// protocol, program survival, renderer self-heal) as a released 2.0.1
// (commit c70dadf). The snapshot content was already byte-identical to
// the fork lib/ + test/; this guard pins the promoted fork metadata so a
// future re-vendor cannot silently regress the version or repoint the
// repository URLs at the upstream owner (codenameakshay) while the fork
// is the actual source of truth. Static pins follow the
// quickjs_runtime_vendor_pin_test.dart pattern.
import 'dart:io';

import 'package:test/test.dart';

const vendorPubspecPath = 'vendor/dart_tui/pubspec.yaml';

void main() {
  test('vendor/dart_tui tracks IstiN/dart_tui@2.0.1', () {
    final pubspec = File(vendorPubspecPath).readAsStringSync();
    expect(
      RegExp(r'^version:\s*2\.0\.1\s*$', multiLine: true).hasMatch(pubspec),
      isTrue,
      reason:
          '$vendorPubspecPath must carry the IstiN fork release 2.0.1 '
          '(commit c70dadf promotes the local patches to main) — a drift '
          'back to 2.0.0 hides which patch set the vendored snapshot '
          'represents.',
    );
    expect(
      pubspec,
      contains('https://github.com/IstiN/dart_tui'),
      reason:
          'homepage/repository must point at the IstiN fork — the snapshot '
          'is consumed from vendor/dart_tui via pubspec_overrides.yaml and '
          'the fork, not upstream codenameakshay/dart_tui, is its source.',
    );
    expect(
      pubspec,
      isNot(contains('codenameakshay')),
      reason:
          'the upstream owner URL must not survive a re-vendor — it would '
          'misattribute the fork patches (keyboard protocol, program '
          'survival) to a repository that does not contain them.',
    );
  });
}
