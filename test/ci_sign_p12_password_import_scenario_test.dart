// gh-2887 — behavioral replay of the failing `ci-sign install` shapes
// against a stubbed macOS `security` binary (no macOS required: the stub
// emulates the security(1) surface scripts/ci-sign exercises —
// create/unlock keychain, find-certificate, find-identity, import,
// delete-identity, set-key-partition-list — and verifies p12 passwords
// with real openssl).
//
// Incident shapes reproduced (see test/ci_sign_p12_password_import_guard_test.dart
// for the evidence chain and outputs/gh-2887/rca.md):
//
//   A  12-31 05:36Z daily leg: the secret P12's real MAC password no
//      longer matches the configured password secret (here: payload has
//      an EMPTY password, secret holds a stale non-empty one) while the
//      certificate was rotated. Before the fix the import died with
//      "MAC verification failed (wrong password?)"; after the fix the
//      install resolves the EFFECTIVE password, warns, removes the
//      genuinely present previous identity, imports and updates the
//      manifest — the leg self-heals.
//   B  macOS refuses the original container (OpenSSL 3 modern-PBE MAC
//      check) but accepts the legacy re-wrap: the stub refuses the
//      original payload and the retry imports cert.rewrap.p12 → exit 0.
//   C  the manifest pin points at an identity that is already gone
//      (keychain wiped by a --force provisioning run): the stale-pin
//      delete must degrade to a plain notice — never a bogus
//      ##[error] — and the install proceeds.
//   D  cert-only payload (no private key): import "succeeds" but no
//      identity forms; the command must die AFTER printing the key
//      inventory and naming the CERT-ONLY re-export the owner must do.
//
// Deterministic: temp $HOME, stubbed security, real openssl, no network
// (the WWDR G6 fingerprint is served by the stub so no curl runs).
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

const g6Sha1 = '0BE38BFE21FD434D8CC51CBE0E2BC7758DDBF97B';

final shimSecurity = r'''
#!/usr/bin/env bash
# Stub of macOS security(1) for ci-sign harness tests.
STATE="${FAKE_CI_SIGN_STATE:?}"
case "$1" in
  create-keychain|unlock-keychain|set-key-partition-list|list-keychains)
    exit 0 ;;
  find-certificate)
    printf '%s\n' "$G6_SHA1"
    exit 0 ;;
  find-identity)
    [ -f "$STATE" ] || exit 0
    i=0
    while IFS= read -r fp; do
      [ -n "$fp" ] || continue
      i=$((i + 1))
      printf ' %d) %s "Test Identity (FA harness)"\n' "$i" "$fp"
    done < "$STATE"
    exit 0 ;;
  delete-identity)
    fp=""
    prev=""
    for a in "$@"; do
      if [ "$prev" = "-Z" ]; then fp="$a"; fi
      prev="$a"
    done
    [ -n "$fp" ] || exit 1
    [ -f "$STATE" ] || exit 1
    grep -vx "$fp" "$STATE" > "$STATE.tmp" || true
    mv "$STATE.tmp" "$STATE"
    exit 0 ;;
  import)
    shift
    f=""; pw=""
    while [ $# -gt 0 ]; do
      case "$1" in
        -P) pw="$2"; shift 2 ;;
        -k|-T) shift 2 ;;
        *) f="$1"; shift ;;
      esac
    done
    if [ -n "${FAKE_CI_SIGN_FAIL_P12:-}" ] && [ "$(basename "$f")" = "$FAKE_CI_SIGN_FAIL_P12" ]; then
      printf 'security: SecKeychainItemImport: MAC verification failed during PKCS12 import (wrong password?)\n' >&2
      exit 51
    fi
    t="$(mktemp -d)"
    # macOS imports BOTH modern (AES/PBKDF2) and legacy (RC2/3DES) p12
    # containers natively — emulate that by trying the plain read first,
    # then the legacy provider.
    leg=""
    if ! openssl pkcs12 -passin "pass:$pw" -in "$f" -clcerts -nokeys -out "$t/c.pem" 2>/dev/null; then
      if openssl pkcs12 -legacy -passin "pass:$pw" -in "$f" -clcerts -nokeys -out "$t/c.pem" 2>/dev/null; then
        leg="-legacy"
      else
        rm -rf "$t"
        printf 'security: SecKeychainItemImport: MAC verification failed during PKCS12 import (wrong password?)\n' >&2
        exit 51
      fi
    fi
    openssl pkcs12 $leg -passin "pass:$pw" -in "$f" -nocerts -nodes -out "$t/k.pem" 2>/dev/null
    if grep -q "BEGIN PRIVATE KEY" "$t/k.pem" 2>/dev/null; then
      openssl x509 -in "$t/c.pem" -noout -fingerprint -sha1 | sed 's/^.*=//; s/://g' >> "$STATE"
    fi
    rm -rf "$t"
    exit 0 ;;
  *)
    echo "stub: unhandled security subcommand: $*" >&2
    exit 64 ;;
esac
''';

({String b64, String sha1}) buildP12({
  required String cn,
  required String password,
  bool certOnly = false,
}) {
  final dir = Directory.systemTemp.createTempSync('fa-p12-');
  run('openssl', ['genrsa', '-out', '${dir.path}/k.pem', '2048']);
  run('openssl', [
    'req',
    '-x509',
    '-new',
    '-key',
    '${dir.path}/k.pem',
    '-subj',
    '/CN=$cn/O=FA Test/C=US',
    '-days',
    '30',
    '-out',
    '${dir.path}/c.pem',
  ]);
  final args = [
    'pkcs12',
    '-export',
    '-in',
    '${dir.path}/c.pem',
    '-passout',
    'pass:$password',
  ];
  if (certOnly) {
    // Cert-only export must not ask openssl to pair a private key.
    args.add('-nokeys');
  } else {
    args.addAll(['-inkey', '${dir.path}/k.pem']);
  }
  final out = '${dir.path}/payload.p12';
  run('openssl', [...args, '-out', out]);
  final bytes = File(out).readAsBytesSync();
  final sha1 = run('openssl', [
    'x509',
    '-in',
    '${dir.path}/c.pem',
    '-noout',
    '-fingerprint',
    '-sha1',
  ]).replaceAll(RegExp(r'^.*='), '').replaceAll(':', '');
  dir.deleteSync(recursive: true);
  return (b64: base64.encode(bytes), sha1: sha1);
}

String run(String exe, List<String> args) {
  final r = Process.runSync(exe, args);
  if (r.exitCode != 0) {
    throw StateError(
      '$exe ${args.join(" ")} failed (${r.exitCode}): ${r.stderr}',
    );
  }
  return r.stdout.toString().trim();
}

void main() {
  late Directory sandbox;
  late String statePath;
  late String manifestPath;

  setUp(() {
    sandbox = Directory.systemTemp.createTempSync('fa-cisign-harness-');
    statePath = '${sandbox.path}/keychain-state';
    manifestPath = '${sandbox.path}/home/.config/ci-sign/labels/fa-ios';
    final shim = File('${sandbox.path}/bin/security')
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(shimSecurity);
    Process.runSync('chmod', ['755', shim.path]);
  });

  tearDown(() {
    sandbox.deleteSync(recursive: true);
  });

  Map<String, String> env({
    required String p12B64,
    required String p12Password,
    bool githubActions = false,
    String failP12 = '',
  }) {
    final path = Platform.environment['PATH'] ?? '';
    return {
      'PATH': '${sandbox.path}/bin:$path',
      'HOME': '${sandbox.path}/home',
      'CI_SIGN_KEYCHAIN': '${sandbox.path}/kc.keychain-db',
      'CI_SIGN_KEYCHAIN_PASSWORD': 'harness-kc-pw',
      'FAKE_CI_SIGN_STATE': statePath,
      'G6_SHA1': g6Sha1,
      'CI_SIGN_FA_IOS_P12_B64': p12B64,
      'CI_SIGN_FA_IOS_P12_PASSWORD': p12Password,
      if (githubActions) 'GITHUB_ACTIONS': 'true',
      if (failP12.isNotEmpty) 'FAKE_CI_SIGN_FAIL_P12': failP12,
    };
  }

  /// Runs install with ONLY the scenario env (a full env map is built by
  /// [env]; this helper splices the process env so PATH/system vars are
  /// preserved).
  ProcessResult runInstall(Map<String, String> scenarioEnv) {
    final merged = Map<String, String>.from(Platform.environment)
      ..addAll(scenarioEnv);
    return Process.runSync('scripts/ci-sign', [
      'install',
      'fa-ios',
    ], environment: merged);
  }

  test(
    'A: empty-password payload + stale configured password self-heals (the gh-2887 leg shape)',
    () {
      final old = buildP12(cn: 'FA Old Distribution', password: 'oldpw');
      final newCert = buildP12(cn: 'FA New Distribution', password: '');
      File(statePath).writeAsStringSync('${old.sha1}\n');
      File(manifestPath)
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('sha1=${old.sha1}\n');

      final r = runInstall(
        env(p12B64: newCert.b64, p12Password: 'stale-configured-password'),
      );

      expect(
        r.exitCode,
        0,
        reason: 'install must self-heal: ${r.stderr}\n${r.stdout}',
      );
      expect(
        r.stderr,
        contains('WARN: configured P12 password'),
        reason: 'the password/payload mismatch must be surfaced to the owner',
      );
      expect(r.stdout, contains("installed identity for 'fa-ios'"));
      // Manifest re-pinned to the NEW fingerprint.
      expect(
        File(manifestPath).readAsStringSync(),
        contains('sha1=${newCert.sha1}'),
      );
      // The genuinely present previous identity was removed; the new one imported.
      final state = File(statePath).readAsStringSync();
      expect(state, isNot(contains(old.sha1)));
      expect(state, contains(newCert.sha1));
    },
  );

  test(
    'B: macOS refusing the original container falls back to the legacy re-wrap',
    () {
      final cert = buildP12(cn: 'FA Rewrap Distribution', password: 'goodpw');
      File(manifestPath)
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('sha1=0000000000000000000000000000000000000000\n');

      final r = runInstall(
        env(p12B64: cert.b64, p12Password: 'goodpw', failP12: 'cert.p12'),
      );

      expect(
        r.exitCode,
        0,
        reason:
            're-wrap retry must rescue the import: ${r.stderr}\n${r.stdout}',
      );
      expect(
        r.stderr,
        contains('re-wrapping the payload to a legacy-compatible PKCS12'),
      );
      expect(
        r.stderr,
        contains('security import failed:'),
        reason: 'the original refusal must be quoted for triage',
      );
      expect(
        File(manifestPath).readAsStringSync(),
        contains('sha1=${cert.sha1}'),
      );
      expect(File(statePath).readAsStringSync(), contains(cert.sha1));
    },
  );

  test(
    'C: stale manifest pin whose identity is already gone — plain notice, no bogus ##[error]',
    () {
      final cert = buildP12(cn: 'FA Rotation Distribution', password: 'pw');
      final goneFp =
          '43AEC254FFF1129FBFD09AEA4230320AEF4BA5B0'; // not in keychain state
      File(manifestPath)
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('sha1=$goneFp\n');

      final r = runInstall(
        env(p12B64: cert.b64, p12Password: 'pw', githubActions: true),
      );

      expect(r.exitCode, 0, reason: '${r.stderr}\n${r.stdout}');
      expect(r.stdout, contains('is already absent — skipping removal'));
      expect(
        '${r.stdout}${r.stderr}',
        isNot(contains('could not remove previous identity')),
        reason:
            'an absent identity must not emit the bogus ##[error] annotation',
      );
      expect(
        File(manifestPath).readAsStringSync(),
        contains('sha1=${cert.sha1}'),
      );
    },
  );

  test(
    'D: cert-only payload dies with key inventory + CERT-ONLY re-export guidance',
    () {
      final cert = buildP12(
        cn: 'FA CertOnly Distribution',
        password: 'pw',
        certOnly: true,
      );
      File(manifestPath)
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('sha1=1111111111111111111111111111111111111111\n');

      final r = runInstall(env(p12B64: cert.b64, p12Password: 'pw'));

      expect(
        r.exitCode,
        1,
        reason: 'a cert-only p12 can never yield a client certificate',
      );
      expect(r.stderr, contains('pkcs12 key inventory: 0 private key(s)'));
      expect(
        r.stderr,
        contains('CERT-ONLY'),
        reason: 'the owner-facing guidance must name the re-export requirement',
      );
      expect(r.stderr, contains('no client certificate'));
    },
  );
}
