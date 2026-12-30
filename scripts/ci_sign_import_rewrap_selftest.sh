#!/usr/bin/env bash
# Copyright (c) 2026, the Flutter Agent Harness authors.
# Use of this source code is governed by a MIT license that can be found
# in the LICENSE file.
#
# ci_sign_import_rewrap_selftest.sh — fixture self-test for the gh-2886
# ci-sign import re-wrap fallback (scripts/ci-sign, `install` command).
#
# The gh-2886 incident (2026-12-30, build-macos 52813436102 → tag train
# 52807455179): the fa-macos distribution certificate EXPIRED mid-day
# (10:26 codesign "43AEC254…: no identity found" after a 10:03 "up to
# date"; 14:47 re-import of the same expired P12 died on the validity
# check), the owner rotated MACOS_CERTIFICATE_P12_BASE64, and the rotated
# payload could NOT be imported by macOS:
#   security: SecKeychainItemImport: MAC verification failed during PKCS12
#   import (wrong password?)
# while import_fingerprint (openssl) had read the SAME payload seconds
# earlier — OpenSSL tolerates PKCS12 dialects/password encodings that
# macOS' importer rejects. `security import` is a single unguarded call,
# so every build-macos leg red-ed and the tag train shipped mac-less.
#
# The fix: when the direct `security import` fails and the payload is
# openssl-readable (guaranteed — import_fingerprint already parsed it),
# re-wrap it via openssl into the legacy PKCS12 form macOS has imported
# natively in every previous provisioning (decrypt with the secret
# password, else the empty password; re-export `-legacy` with an EMPTY
# password) and import the re-wrapped P12. The identity is preserved
# bit-for-bit (the manifest pins its SHA-1); only the transport changes.
#
# Proves, on a PATH-stubbed security(1) (no macOS, no keychain, no
# network) against the REAL scripts/ci-sign — same discipline as
# release_macos_app_assets_selftest.sh (gh-2718) / release_dedupe_selftest.sh
# (gh-1625):
#   AC1  MAC-incompatible payload (openssl-readable, macOS rejects — the
#        v1.0.929 class): install exits 0, the fallback warning is logged,
#        the stub imports the RE-WRAPPED file (not the original payload)
#        with an EMPTY password, and the manifest pins the same SHA-1 the
#        source cert carries (identity survives the round-trip);
#   AC2  healthy payload: direct import with the secret password, NO
#        fallback fired (the happy path is byte-identical to pre-gh-2886
#        behavior);
#   AC3  empty-password payload (openssl's empty-password fallback is the
#        only reader — the other rotated-secret hypothesis): same fallback
#        contract as AC1, rc 0;
#   AC4  unreadable payload (openssl reads neither password): rc 1 with
#        the loud "cannot read P12" diagnostics and NO stub import ever
#        attempted — the fallback can never turn garbage into a green
#        install;
#   AC5  stub-contract drift fails loudly: a security(1) subcommand the
#        scenarios never expect makes the stub exit 1, so a ci-sign change
#        that grows a new keychain call cannot silently pass the selftest.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="$HERE/ci-sign"
TMP="$(mktemp -d)"
KEEP_TMP="${KEEP_TMP:-}"
trap '[ -n "$KEEP_TMP" ] || rm -rf "$TMP"' EXIT

PASS=0; FAIL=0
ok()   { PASS=$((PASS + 1)); echo "ok  - $1"; }
bad()  { FAIL=$((FAIL + 1)); echo "FAIL - $1" >&2; }
assert_contains() { # assert_contains <haystack> <needle> <what>
  case "$1" in *"$2"*) ok "$3" ;; *) bad "$3 (missing: $2)" ;; esac
}
assert_not_contains() { # assert_not_contains <haystack> <needle> <what>
  case "$1" in *"$2"*) bad "$3 (unexpected: $2)" ;; *) ok "$3" ;; esac
}

# ── fixture P12s (real openssl; the stub decides importability by hash) ──
FIX="$TMP/fix"; mkdir -p "$FIX"
openssl req -x509 -newkey rsa:2048 -keyout "$FIX/k.pem" -out "$FIX/c.pem" -nodes \
  -subj "/CN=Apple Distribution: Stub (YP9HC3USZ3)" -days 30 2>/dev/null
LEGACY_PW="legacy-secret"
MODERN_PW="modern-secret"
# legacy dialect (3DES/SHA1 — what macOS has always imported): the AC2 happy path
openssl pkcs12 -export -legacy -passout "pass:$LEGACY_PW" \
  -in "$FIX/c.pem" -inkey "$FIX/k.pem" -out "$FIX/legacy.p12" 2>/dev/null
# modern dialect (OpenSSL 3 defaults) — stands in for the rotated P12 macOS rejects
openssl pkcs12 -export -passout "pass:$MODERN_PW" \
  -in "$FIX/c.pem" -inkey "$FIX/k.pem" -out "$FIX/modern.p12" 2>/dev/null
# modern dialect with an EMPTY password — the second rotated-secret hypothesis
openssl pkcs12 -export -passout "pass:" \
  -in "$FIX/c.pem" -inkey "$FIX/k.pem" -out "$FIX/empty.p12" 2>/dev/null
# unreadable payload: valid base64, not a P12
head -c 256 /dev/urandom | base64 > "$FIX/garbage.b64"

CERT_FP="$(openssl x509 -in "$FIX/c.pem" -noout -fingerprint -sha1 | sed 's/^.*=//; s/://g' | tr 'A-F' 'a-f')"
HASH() { sha256sum "$1" | cut -d' ' -f1; }

# ── the security(1) stub: answers exactly the subcommands ci-sign uses ──
STUB="$TMP/bin"; mkdir -p "$STUB"
cat > "$STUB/security" <<'STUB_EOF'
#!/usr/bin/env bash
# macOS security(1) stub for the ci-sign import re-wrap selftest (gh-2886).
set -u
LOG="${CI_SIGN_STUB_LOG:?}"
IDS="${CI_SIGN_STUB_IDS:?}"
BADLIST="${CI_SIGN_STUB_BADLIST:?}"
DERIVED="${CI_SIGN_STUB_DERIVED:?}"
case "${1:-}" in
  create-keychain|unlock-keychain|delete-identity|set-key-partition-list)
    exit 0 ;;
  find-certificate)
    # emit the pinned WWDR G6 sha1 so ci-sign skips the curl import
    printf '  SHA-1: 0BE38BFE21FD434D8CC51CBE0E2BC7758DDBF97B Apple Worldwide Developer Relations G6\n'
    exit 0 ;;
  find-identity)
    cat "$IDS"
    exit 0 ;;
  import)
    FILE="${2:?stub: import needs a file}"; PW=""; prev=""
    for a in "$@"; do case "$prev" in -P) PW="$a";; esac; prev="$a"; done
    echo "import $(basename "$FILE") pw=${PW}" >> "$LOG"
    H="$(sha256sum "$FILE" 2>/dev/null | cut -d' ' -f1)"
    if grep -qxF "$H" "$BADLIST"; then
      echo "security: SecKeychainItemImport: MAC verification failed during PKCS12 import (wrong password?)" >&2
      exit 1
    fi
    # honest identity derivation from the ACCEPTED payload (pw/legacy matrix)
    FP=""
    for pw in "$PW" ""; do
      for legacy in "-legacy" ""; do
        if openssl pkcs12 $legacy -passin "pass:$pw" -in "$FILE" -clcerts -nokeys \
             -out "$DERIVED/c.pem" 2>/dev/null; then
          FP="$(openssl x509 -in "$DERIVED/c.pem" -noout -fingerprint -sha1 2>/dev/null \
            | sed 's/^.*=//; s/://g' | tr 'A-F' 'a-f')"
          break 2
        fi
      done
    done
    [ -n "$FP" ] || { echo "stub: imported payload unreadable" >&2; exit 1; }
    printf '   1) %s "Apple Distribution: Stub (YP9HC3USZ3)"\n' "$FP" > "$IDS"
    printf '     1 valid identities found\n' >> "$IDS"
    exit 0 ;;
  *)
    echo "stub: unexpected security subcommand: $*" >&2
    exit 1 ;;
esac
STUB_EOF
chmod +x "$STUB/security"

# run_install <scene> <b64file> <password> [bad-sha256...] — scenario
# sandbox: fresh HOME (manifest + lock), stub env, ci-sign output captured.
# Leaves rc in $SCEN_RC, stderr in $SCEN_ERR, stub log in $SCEN_LOG.
run_install() {
  SCEN="$1"; local b64="$2" pw="$3"; shift 3
  SCEN="$TMP/$SCEN"; mkdir -p "$SCEN/home" "$SCEN/kc" "$SCEN/derived"
  : > "$SCEN/ids"
  SCEN_LOG="$SCEN/stub.log"; : > "$SCEN_LOG"
  SCEN_ERR="$SCEN/ci-sign.err"
  : > "$SCEN/bad.list"; local h; for h in "$@"; do echo "$h" >> "$SCEN/bad.list"; done
  if SCEN_P12_B64="$(base64 -w0 "$b64")" SCEN_P12_PW="$pw" \
  HOME="$SCEN/home" \
  CI_SIGN_KEYCHAIN="$SCEN/kc/signing.keychain-db" \
  CI_SIGN_KEYCHAIN_PASSWORD="kc-pass" \
  CI_SIGN_STUB_LOG="$SCEN_LOG" CI_SIGN_STUB_IDS="$SCEN/ids" \
  CI_SIGN_STUB_BADLIST="$SCEN/bad.list" CI_SIGN_STUB_DERIVED="$SCEN/derived" \
  CI_SIGN_P12_B64_ENV="SCEN_P12_B64" CI_SIGN_P12_PASSWORD_ENV="SCEN_P12_PW" \
    PATH="$STUB:$PATH" bash "$SCRIPT" install fa-macos \
    > "$SCEN/ci-sign.out" 2> "$SCEN_ERR"; then
    SCEN_RC=0
  else
    SCEN_RC=$?
  fi
}

HAS_MANIFEST_FP() { # HAS_MANIFEST_FP <expected-sha1>
  local got; got="$(sed -n 's/^sha1=//p' "$SCEN/home/.config/ci-sign/labels/fa-macos" 2>/dev/null || true)"
  [ "$(printf '%s' "$got" | tr 'a-f' 'A-F')" = "$(printf '%s' "$1" | tr 'a-f' 'A-F')" ]
}

# ── AC1: MAC-incompatible (openssl-readable) payload — the v1.0.929 class ──
run_install scene1 "$FIX/modern.p12" "$MODERN_PW" "$(HASH "$FIX/modern.p12")"
[ "$SCEN_RC" -eq 0 ] && ok "AC1 install exits 0 with the re-wrap fallback" || bad "AC1 install exits 0 with the re-wrap fallback (rc $SCEN_RC)"
ERR=$(cat "$SCEN_ERR")
assert_contains "$ERR" "re-wrap" "AC1 fallback warning is logged"
assert_contains "$(cat "$SCEN_LOG")" "import cert.p12 pw=$MODERN_PW" \
  "AC1 the direct import WAS attempted (and stub-rejected)"
assert_contains "$(cat "$SCEN_LOG")" "import cert.wrapped.p12 pw=" \
  "AC1 the RE-WRAPPED file is imported with an empty password"
HAS_MANIFEST_FP "$CERT_FP" && ok "AC1 manifest pins the source cert SHA-1 (identity survives the round-trip)" \
  || bad "AC1 manifest pins the source cert SHA-1"
assert_not_contains "$ERR" "re-wrap failed" "AC1 no re-wrap failure noise on the recoverable class"

# ── AC2: healthy payload — direct import, no fallback ──
run_install scene2 "$FIX/legacy.p12" "$LEGACY_PW"
[ "$SCEN_RC" -eq 0 ] && ok "AC2 healthy payload installs" || bad "AC2 healthy payload installs (rc $SCEN_RC)"
assert_contains "$(cat "$SCEN_LOG")" "import cert.p12 pw=$LEGACY_PW" \
  "AC2 the original payload is imported with the secret password"
ERR=$(cat "$SCEN_ERR")
assert_not_contains "$ERR" "re-wrap" "AC2 no fallback fired on the happy path"
HAS_MANIFEST_FP "$CERT_FP" && ok "AC2 manifest pins the source cert SHA-1" || bad "AC2 manifest pins the source cert SHA-1"

# ── AC3: empty-password payload (the other rotated-secret hypothesis) ──
run_install scene3 "$FIX/empty.p12" "not-the-real-password" "$(HASH "$FIX/empty.p12")"
[ "$SCEN_RC" -eq 0 ] && ok "AC3 empty-password payload installs via the fallback" || bad "AC3 empty-password payload installs via the fallback (rc $SCEN_RC)"
assert_contains "$(cat "$SCEN_LOG")" "import cert.wrapped.p12 pw=" \
  "AC3 the RE-WRAPPED file is imported with an empty password"
HAS_MANIFEST_FP "$CERT_FP" && ok "AC3 manifest pins the source cert SHA-1" || bad "AC3 manifest pins the source cert SHA-1"

# ── AC4: unreadable payload — loud failure, never a silent green ──
run_install scene4 "$FIX/garbage.b64" "whatever"
[ "$SCEN_RC" -ne 0 ] && ok "AC4 unreadable payload fails the install" || bad "AC4 unreadable payload fails the install (rc $SCEN_RC)"
ERR=$(cat "$SCEN_ERR")
assert_contains "$ERR" "cannot read P12" "AC4 the loud cannot-read diagnostics are kept"
assert_not_contains "$(cat "$SCEN_LOG")" "import " "AC4 no security import was ever attempted on garbage"

echo
echo "ci_sign_import_rewrap_selftest: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
