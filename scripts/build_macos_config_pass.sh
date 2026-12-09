#!/bin/bash
# build_macos_config_pass.sh — the macOS config-only pass with a BOUNDED
# retry for the flaky SwiftPM generated-floor bump (gh-2726).
#
# Incident (run 48319134389, the v1.0.864 producer behind ci-red gh-2726):
# the no-sandbox lane's `flutter build macos --config-only` pass lost the
# best-effort generated-floor bump. flutter_tools raises the generated
# FlutterGeneratedPluginSwiftPackage floor from its 12.0 default to the
# app's MACOSX_DEPLOYMENT_TARGET only when a silent `xcodebuild
# -showBuildSettings` read succeeds (3-min timeout, 1 retry, failures
# swallowed → empty build settings → bump skipped: build_macos.dart →
# SwiftPackageManager.updateMinimumDeployment). One skip failed the
# gh-1814 min-platform gate (correctly — fail-closed), reddened the whole
# build-macos producer, and the v1.0.864 train published without the
# 13-asset macOS app set (the gh-2718 pre-stage wait reported `missed`,
# the post-publish gate reddened loudly, and a published release is
# immutable for fa-* assets — gh-2042 AC1 — so the set could never
# attach post-publish).
#
# The skip is a PER-INVOCATION FLAKE, not drift: 25 minutes earlier the
# SAME job's first config pass bumped fine (`generated floor 14.0`, gate
# OK, full release build green) and the sibling x86_64 lane started later
# and passed. The gate's own remediation line prescribes exactly what this
# wrapper implements: "re-run the config pass". Each pass re-rolls the
# showBuildSettings read; the tool's migration early-returns on an
# already-migrated pbxproj (no regeneration between passes) and
# updateMinimumDeployment never downgrades, so retries converge on the
# already-generated manifest. The retry triggers ONLY on the gate's
# generated-floor signature — any other gate failure is real lane drift
# and exits immediately (retrying drift buries the diagnosis and burns
# build minutes). Exhausted attempts still fail loud THROUGH the gate
# itself — fail-closed is preserved, never a green skip.
#
# Why not patch flutter_tools / raise the app floor: the runner SDK is
# external to the repo (pinned by the workflow, persistent on fa-m5), and
# the app floor 14.0 is required by the flutter_inappwebview product —
# neither knob is ours to turn from here.
#
# Usage: scripts/build_macos_config_pass.sh [APP_MIN] [MAX_ATTEMPTS]
#   APP_MIN      — the app's minimum macOS version (default 14.0)
#   MAX_ATTEMPTS — config-pass attempts including the first (default 3;
#                  observed skip rate ≈ 1/6 passes → residual miss ≈ 0.3%,
#                  worst-case added latency 2 extra passes ≈ +7 min, inside
#                  the lane budget)
# MUST run with cwd = flutter_app/ (both gh-2726 call sites do: the
# workflow release lane and flutter_app/scripts/build_macos_nosandbox.sh).
# Pinned by test/build_macos_config_pass_retry_test.dart.
set -euo pipefail

APP_MIN="${1:-14.0}"
MAX_ATTEMPTS="${2:-3}"
# gh-2726 rework (review digest): a non-numeric/`<1` attempts argument used
# to make the `[ "$attempt" -ge "$MAX_ATTEMPTS" ]` exhaust check ERROR
# inside the retry branch — the exhaust guard never fired and the wrapper
# looped config passes until the job timeout (review sandbox repro: 1149
# passes/25 s). Both wired call sites pass no arg (default 3), so this is
# operator-misuse armor: fail loud at parse time, before the first pass.
case "$MAX_ATTEMPTS" in
  '' | *[!0-9]*) ;;
  *) [ "$MAX_ATTEMPTS" -ge 1 ] && MAX_ATTEMPTS_OK=1 ;;
esac
if [ "${MAX_ATTEMPTS_OK:-0}" -ne 1 ]; then
  echo "::error::build_macos_config_pass: MAX_ATTEMPTS must be a whole number >= 1 (got '$MAX_ATTEMPTS') — usage: scripts/build_macos_config_pass.sh [APP_MIN] [MAX_ATTEMPTS] (gh-2726)" >&2
  exit 1
fi
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GATE="$SCRIPT_DIR/assert_macos_min_platform.sh"

[ -f "$GATE" ] || {
  echo "::error::build_macos_config_pass: gate script not found at $GATE — the retry must be judged by the gh-1814 gate itself, never by a re-implemented floor check" >&2
  exit 1
}
[ -f macos/Runner.xcodeproj/project.pbxproj ] || {
  echo "::error::build_macos_config_pass must run from flutter_app/ (cwd=$PWD has no macos/ tree) — the config pass and the gate must target the app tree, never the wrong checkout level (gh-2726)" >&2
  exit 1
}

attempt=1
while :; do
  echo "[build_macos_config_pass] config pass $attempt/$MAX_ATTEMPTS (the SwiftPM floor bump re-rolls per pass, gh-2726)..."
  flutter build macos --config-only

  # Capture the gate verdict without letting set -e swallow it (P2: read
  # $? immediately, nothing in between).
  set +e
  gate_out="$(bash "$GATE" "$APP_MIN" "$PWD/.." 2>&1)"
  gate_rc=$?
  set -e
  printf '%s\n' "$gate_out"

  if [ "$gate_rc" -eq 0 ]; then
    exit 0
  fi

  if ! printf '%s\n' "$gate_out" | grep -q "is below the app floor"; then
    echo "::error::min-platform gate failed on a NON-floor signature (attempt $attempt/$MAX_ATTEMPTS) — real lane drift, not the flaky bump; retrying cannot fix it (gh-2726)" >&2
    exit "$gate_rc"
  fi

  if [ "$attempt" -ge "$MAX_ATTEMPTS" ]; then
    echo "::error::min-platform gate failed after $MAX_ATTEMPTS config passes exhausted — the showBuildSettings floor bump skipped on every pass (gh-2726). The gate error above is authoritative; remediation beyond retries: pin the generated floor knob in flutter_tools or raise the app floor." >&2
    exit 1
  fi

  echo "::warning::config pass $attempt: the generated SwiftPM floor bump skipped (gh-2726 flake — the silent xcodebuild -showBuildSettings read failed) — retrying the config pass ($((attempt + 1))/$MAX_ATTEMPTS)..." >&2
  attempt=$((attempt + 1))
done
