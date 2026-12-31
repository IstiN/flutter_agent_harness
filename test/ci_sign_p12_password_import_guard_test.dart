// gh-2887 — daily-publish testflight leg red: `ci-sign install fa-ios`
// dies at `security import` with "MAC verification failed during PKCS12
// import (wrong password?)" while `import_fingerprint` had already
// PARSED the same payload seconds earlier.
//
// Evidence chain (CI logs):
//   12-30 06:38Z build-mobile 52686308419 green — identity 43AEC… up to
//     date, fingerprint == manifest pin.
//   12-30 15:23Z host-signing-provision 52779389025 — "manifest matches
//     but identity invalid — re-importing", import rc=0 but identity
//     absent → die (payload lacked a working identity).
//   12-30 15:30Z host-signing-provision 52780306535 — silent until
//     security import → MAC verification failed (wrong password?).
//   12-31 05:36Z daily 52908184960 — secret fingerprint now DIFFERS from
//     the manifest pin (rotation), "could not remove previous identity
//     43AEC…" (bogus ##[error]: the pinned identity is already gone),
//     then MAC verification failed again → leg red.
//
// In-code root cause: `install` resolves the fingerprint through a
// tolerant openssl chain (configured password → EMPTY password fallback)
// but then always runs `security import -P "$P12_PW"` with the
// CONFIGURED password only. A payload whose effective MAC password
// differs (empty-password export, rotated password) or whose PBE scheme
// openssl reads fine but macOS `security` cannot MAC-verify passes
// fingerprinting and dies at import with a bare, misleading error.
//
// Static workflow-shape asserts (the "workflow-shape test never-again"
// pattern of ci_sign_host_keychain_guard_test.dart / ci_sign_wwdr_g6_guard_test.dart):
//
//   AC1  install resolves an EFFECTIVE p12 password (configured →
//        verified empty fallback) and uses it for `security import`,
//        the manifest extraction and the diagnostics — the configured
//        password never reaches `security import` directly; a mismatch
//        emits a non-fatal warning naming the fix (update the secret).
//   AC2  on `security import` failure the payload is re-wrapped once via
//        `openssl pkcs12 -export` (legacy-compatible PBE where the build
//        supports it) and the import is retried with the effective
//        password; only then the command dies, quoting security's error.
//   AC3  the stale-identity `delete-identity -Z "$OLD_FP"` runs ONLY when
//        `find-identity` still lists the old fingerprint — an
//        already-absent identity logs a plain notice, not a bogus
//        ##[error] annotation (every rotation hit this noise).
//   AC4  when an import returns 0 but the fingerprint still is not a
//        valid identity (the 15:23Z shape), actionable payload
//        diagnostics print BEFORE the die — including a private-key
//        inventory that distinguishes a cert-only p12 (owner must
//        re-export) from expired/revoked.
//   AC5  gh-1954/gh-2026 invariants are preserved: unlock before import,
//        -T partition grants on BOTH imports, partition-list after
//        import, and import_fingerprint keeps its empty-password
//        fallback.
//
// Predicted RED on a pristine tree: AC1–AC4 asserts fail on missing
// constructs in scripts/ci-sign (site: the install branch); AC5 passes.
import 'dart:io';

import 'package:test/test.dart';

void main() {
  final script = File('scripts/ci-sign').readAsStringSync();

  group('gh-2887 effective-password import', () {
    test(
      'AC1: effective password resolved before fingerprint, reused downstream',
      () {
        final decode = script.indexOf('base64 --decode > "\$TMP/cert.p12"');
        final effAssign = script.indexOf('P12_EFF="\$P12_PW"');
        final fpCall = script.indexOf(
          'import_fingerprint "\$TMP/cert.p12" "\$P12_EFF"',
        );
        expect(decode, greaterThan(-1), reason: 'P12 decode missing');
        expect(
          effAssign,
          greaterThan(-1),
          reason: 'install must resolve an effective p12 password (P12_EFF)',
        );
        expect(
          fpCall,
          greaterThan(-1),
          reason:
              'import_fingerprint must be called with the effective password',
        );
        expect(
          effAssign,
          greaterThan(decode),
          reason: 'P12_EFF resolution must sit after the payload decode',
        );
        expect(
          fpCall,
          greaterThan(effAssign),
          reason: 'fingerprint must use the resolved effective password',
        );
      },
    );

    test(
      'AC1: empty-password fallback verified against the payload, warning emitted',
      () {
        // The probe: configured password fails → empty password tried →
        // P12_EFF flipped to empty + non-fatal WARN telling the owner which
        // secret no longer matches.
        expect(
          script,
          contains('-passin "pass:"'),
          reason: 'empty-password probe missing',
        );
        expect(
          script,
          contains('P12_EFF=""'),
          reason: 'fallback must clear P12_EFF',
        );
        expect(
          script,
          contains('WARN: configured P12 password'),
          reason:
              'password/payload mismatch must warn (non-fatal) so the owner '
              'knows the P12 password secret no longer matches the payload',
        );
      },
    );

    test(
      'AC1: security import uses the effective password, never the configured one',
      () {
        expect(
          script,
          contains('security import "\$TMP/cert.p12" -k "\$KC" -P "\$P12_EFF"'),
          reason: 'security import must use the effective password',
        );
        expect(
          script.contains('-P "\$P12_PW"'),
          isFalse,
          reason:
              'the configured password must never reach security import '
              'directly — it may differ from the payload (gh-2887 root cause)',
        );
      },
    );
  });

  group('gh-2887 legacy re-wrap retry', () {
    test(
      'AC2: import failure triggers one openssl re-wrap and a retry with P12_EFF',
      () {
        final firstImport = script.indexOf('security import "\$TMP/cert.p12"');
        final rewrap = script.indexOf('cert.rewrap.p12');
        final retryImport = script.indexOf(
          'security import "\$TMP/cert.rewrap.p12"',
        );
        expect(firstImport, greaterThan(-1), reason: 'first import missing');
        expect(rewrap, greaterThan(-1), reason: 're-wrap payload missing');
        expect(retryImport, greaterThan(-1), reason: 'retry import missing');
        expect(
          rewrap,
          greaterThan(firstImport),
          reason: 're-wrap must run only after the first import failed',
        );
        expect(
          retryImport,
          greaterThan(rewrap),
          reason: 'retry must follow the re-wrap',
        );
        // Two-step re-wrap through openssl with the same effective
        // password (legacy PBE first, plain export as fallback for builds
        // whose openssl lacks the legacy provider), and the unencrypted
        // intermediate PEM destroyed immediately.
        expect(
          script,
          contains('-in "\$TMP/cert.p12" -passin "pass:\$P12_EFF" -nodes'),
          reason: 're-wrap step 1: decrypt the payload to PEM with P12_EFF',
        );
        expect(
          script,
          contains('-export -in "\$TMP/rewrap.pem" -passout "pass:\$P12_EFF"'),
          reason: 're-wrap step 2: re-export from the PEM with P12_EFF',
        );
        expect(
          script,
          contains('rm -f "\$TMP/rewrap.pem"'),
          reason:
              'the unencrypted intermediate PEM (private key!) must be '
              'destroyed immediately after the re-export',
        );
        expect(
          script.contains(
            'security import "\$TMP/cert.rewrap.p12" -k "\$KC" -P "\$P12_EFF"',
          ),
          isTrue,
          reason: 'retry import must also use the effective password',
        );
        expect(
          script,
          contains('even after legacy re-wrap'),
          reason:
              'the final import failure must be attributed to the re-wrap attempt',
        );
      },
    );

    test(
      'AC2: re-wrap is guarded so a fatal import failure never bypasses it',
      () {
        // The first import must be under `if !` (stderr captured) — a bare
        // import line under set -e would die before the retry could run.
        expect(
          script,
          contains(RegExp(r'if ! security import "\$TMP/cert\.p12"')),
          reason:
              'first import must be conditional (if !) so the re-wrap retry is reachable',
        );
      },
    );
  });

  group('gh-2887 stale-identity delete guard', () {
    test(
      'AC3: delete-identity runs only when the old fingerprint still exists',
      () {
        final existsCheck = script.indexOf('grep -qi "\$OLD_FP"');
        final delete = script.indexOf('security delete-identity -Z "\$OLD_FP"');
        expect(
          existsCheck,
          greaterThan(-1),
          reason: 'existence check for the previous identity missing',
        );
        expect(
          delete,
          greaterThan(-1),
          reason: 'delete-identity for OLD_FP missing',
        );
        expect(
          delete,
          greaterThan(existsCheck),
          reason:
              'delete-identity must be guarded by a find-identity existence '
              'check — an absent identity must not emit a bogus ##[error]',
        );
        expect(
          script,
          contains('is already absent'),
          reason:
              'absent previous identity must log a plain notice (no ##[error])',
        );
      },
    );
  });

  group('gh-2887 post-import identity diagnostics', () {
    test(
      'AC4: rc=0 import without a valid identity prints key inventory before dying',
      () {
        final keyInventory = script.indexOf('pkcs12 key inventory');
        final finalDie = script.indexOf('not a valid codesigning identity');
        expect(
          keyInventory,
          greaterThan(-1),
          reason: 'private-key inventory diagnostic missing',
        );
        expect(
          finalDie,
          greaterThan(-1),
          reason: 'final identity check missing',
        );
        expect(
          keyInventory,
          lessThan(finalDie),
          reason:
              'diagnostics must print BEFORE the die (15:23Z shape: rc=0, no identity)',
        );
        expect(
          script,
          contains('-nocerts -nodes'),
          reason: 'key inventory needs the cert-less, decrypted pkcs12 view',
        );
        expect(
          script,
          contains('cert-only'),
          reason:
              'diagnostics must name the cert-only export case — only the '
              'owner can re-export a p12 with its private key',
        );
      },
    );
  });

  group('gh-2887 prior signing invariants preserved', () {
    test(
      'AC5: unlock before import, -T grants on both imports, partition list kept',
      () {
        final unlock = script.indexOf(
          'security unlock-keychain -p "\$(kc_password)" "\$KC"',
        );
        final firstImport = script.indexOf('security import "\$TMP/cert.p12"');
        expect(
          unlock,
          greaterThan(-1),
          reason: 'unlock before import missing (gh-1954)',
        );
        expect(
          firstImport,
          greaterThan(unlock),
          reason: 'unlock must precede the import (gh-1954)',
        );
        expect(
          script.contains('-T /usr/bin/codesign'),
          isTrue,
          reason: '-T codesign grant missing (gh-2026)',
        );
        expect(
          script.contains('-T /usr/bin/productbuild'),
          isTrue,
          reason: '-T productbuild grant missing (gh-2026)',
        );
        expect(
          script.contains('security set-key-partition-list'),
          isTrue,
          reason: 'partition-list step missing (no GUI prompts)',
        );
      },
    );

    test('AC5: import_fingerprint keeps its empty-password fallback', () {
      final fn = script.indexOf('import_fingerprint()');
      final nextFn = script.indexOf('verify_label_identity()');
      expect(fn, greaterThan(-1));
      expect(nextFn, greaterThan(fn));
      final body = script.substring(fn, nextFn);
      expect(
        body,
        contains('-passin "pass:"'),
        reason:
            'fingerprint tolerance must stay (it is what masks nothing now)',
      );
    });
  });
}
