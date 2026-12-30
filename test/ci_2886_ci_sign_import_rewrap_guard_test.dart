// gh-2886 — the ci-sign import re-wrap fallback: a rotated, openssl-readable
// P12 must never red the macOS legs again because macOS' PKCS12 importer is
// stricter than OpenSSL.
//
// Incident chain (2026-12-30, tag train 52807455179 → this ticket):
//
//   1. The fa-macos Apple distribution certificate EXPIRED mid-day:
//      10:03:58Z ci-sign reported `identity for 'fa-macos' is up to date
//      (43AEC254FFF1129FBFD09AEA4230320AEF4BA5B0)` and doctor OK, then
//      10:26:46Z xcodebuild's codesign died with
//      `43AEC254FFF1129FBFD09AEA4230320AEF4BA5B0: no identity found`
//      (codesign filters expired certs out of valid identity resolution);
//      14:47:36Z `manifest matches but identity invalid — re-importing`
//      re-imported the SAME expired P12 and died on the post-import
//      validity check ("expired, revoked, or key/cert mismatch").
//   2. The owner rotated MACOS_CERTIFICATE_P12_BASE64 (fingerprint no
//      longer matches the manifest pin), and the rotated payload could
//      NOT be imported by macOS — run 52813436102, both matrix legs:
//        security: SecKeychainItemImport: MAC verification failed during
//        PKCS12 import (wrong password?)
//      while import_fingerprint (openssl) had read the SAME payload
//      seconds earlier (secret password or its empty-password fallback).
//      `security import` was a single unguarded call, so under set -e the
//      provisioning step — and with it every build-macos leg — died.
//   3. The parent tag train waited out the dead child (112 min bounded
//      wait), published v1.0.929 WITHOUT the mac set, and the gh-2718
//      gate failed fail-closed → this ticket.
//
// The fix contract: when the direct `security import` fails and the
// payload is openssl-readable (guaranteed — import_fingerprint parsed it
// before the import), ci-sign re-wraps the payload into the legacy PKCS12
// form macOS has imported natively in every previous provisioning
// (decrypt with the secret password, else the empty password; re-export
// `-legacy` with an EMPTY password) and imports the re-wrapped P12. The
// identity is preserved bit-for-bit (the manifest pins its SHA-1); only
// the transport changes. An openssl-unreadable payload never reaches the
// import (import_fingerprint dies first) — the fallback can never turn
// garbage into a green install.
//
// Static wiring asserts (the workflow-shape-guard pattern) pinning the
// BEHAVIORAL fixture selftest scripts/ci_sign_import_rewrap_selftest.sh
// (aab-gate-selftest pattern — it drives the REAL ci-sign on a
// PATH-stubbed security(1)):
//
//   AC1  the direct `security import` is guarded (if ! …) and the re-wrap
//        fallback is wired at that site: fallback warning, wrapped
//        payload file, `-export` with the OSS_LEGACY dialect, empty
//        `-passout`/`-P` transport password, and a loud die when openssl
//        cannot decrypt (no silent pass);
//   AC2  ordering: the openssl readability gate (import_fingerprint /
//        "cannot read P12") precedes the fallback — garbage never
//        imports;
//   AC3  the behavioral selftest exists, is executable, drives the REAL
//        scripts/ci-sign (no copy), stubs security(1) on PATH, and covers
//        all three payload classes (MAC-incompatible, empty-password,
//        unreadable) plus the happy path;
//   AC4  ci.yml runs the selftest (a rotting selftest is a dead selftest).
import 'dart:io';

import 'package:test/test.dart';

String read(String path) => File(path).readAsStringSync();

void main() {
  final ciSign = read('scripts/ci-sign');
  final ciSignLines = ciSign.split('\n');

  int lineOf(String needle) {
    final i = ciSignLines.indexWhere((l) => l.contains(needle));
    expect(i, isNonNegative, reason: 'scripts/ci-sign must contain "$needle"');
    return i;
  }

  test('AC1 — the import site is guarded and the gh-2886 re-wrap fallback '
      'is wired into scripts/ci-sign', () {
    final importGuard = lineOf('if ! security import');
    expect(
      ciSignLines.sublist(importGuard, importGuard + 8).join('\n'),
      contains('-T /usr/bin/codesign'),
      reason: 'the guarded call must stay the gh-2026 -T grant form',
    );

    final fallbackZone = ciSignLines
        .sublist(importGuard, ciSignLines.length)
        .join('\n');

    expect(
      fallbackZone,
      contains('re-wrapping'),
      reason:
          'the fallback must log its activation (incident forensics '
          'need the breadcrumb in the job log)',
    );
    expect(
      fallbackZone,
      contains('cert.wrapped.p12'),
      reason:
          'the re-wrapped payload must be a separate file — the '
          'original bytes stay untouched for forensics',
    );
    expect(
      fallbackZone,
      contains('-export \$OSS_LEGACY'),
      reason:
          'the re-export must use the legacy PKCS12 dialect (3DES/SHA1 '
          '— what macOS imports natively), matching the reader dialect',
    );
    expect(
      fallbackZone,
      contains('passin "pass:"'),
      reason:
          'the decrypt must fall back to the EMPTY password — the '
          'empty-password rotated-secret hypothesis (import_fingerprint '
          'precedent)',
    );
    expect(
      fallbackZone,
      contains('-P ""'),
      reason:
          'the wrapped import must drop the password dimension '
          'entirely (the keychain is the protection boundary)',
    );
    expect(
      fallbackZone,
      contains('re-wrap failed'),
      reason:
          'an openssl-undecryptable payload must die loudly with the '
          're-export remediation pointer — never a silent pass',
    );
    expect(
      fallbackZone,
      contains('gh-2886'),
      reason: 'incident forensics breadcrumbs keep the full issue number',
    );
  });

  test('AC2 — the openssl readability gate precedes the fallback: garbage '
      'never imports', () {
    final readGate = lineOf('cannot read P12');
    final fallback = lineOf('if ! security import');
    expect(
      readGate < fallback,
      isTrue,
      reason:
          'import_fingerprint ("cannot read P12") must run BEFORE the '
          'guarded import: the fallback only fires for payloads openssl '
          'already parsed — it can never manufacture a valid identity '
          'from garbage',
    );
  });

  test('AC3 — the behavioral selftest drives the REAL ci-sign and covers '
      'every payload class', () {
    final selftest = read('scripts/ci_sign_import_rewrap_selftest.sh');
    final mode = File(
      'scripts/ci_sign_import_rewrap_selftest.sh',
    ).statSync().mode;
    // 0o111 = 73 (executable bits r-x for owner/group/other)
    expect(
      (mode & 73) != 0,
      isTrue,
      reason:
          'the selftest must be executable (repo convention for '
          'scripts/*_selftest.sh)',
    );
    expect(
      selftest,
      contains('SCRIPT="\$HERE/ci-sign"'),
      reason:
          'the selftest must dispatch the REAL scripts/ci-sign — a '
          'copied script under test proves nothing',
    );
    expect(
      selftest,
      contains('PATH="\$STUB:\$PATH"'),
      reason:
          'the selftest must stub security(1) on PATH (no macOS '
          'keychain in CI)',
    );
    for (final needle in <String>[
      'modern.p12', // MAC-incompatible, openssl-readable (v1.0.929 class)
      'empty.p12', // empty-password rotated-secret hypothesis
      'garbage.b64', // unreadable — loud failure, no import
      'legacy.p12', // healthy happy path, no fallback
    ]) {
      expect(
        selftest,
        contains(needle),
        reason: 'the selftest must cover the $needle payload class',
      );
    }
  });

  test('AC4 — ci.yml runs the selftest (a rotting selftest is a dead '
      'selftest)', () {
    final ci = read('.github/workflows/ci.yml');
    expect(
      ci,
      contains('bash scripts/ci_sign_import_rewrap_selftest.sh'),
      reason: 'the selftest must be wired into the CI static gate',
    );
  });
}
