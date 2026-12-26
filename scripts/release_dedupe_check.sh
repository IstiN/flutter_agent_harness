#!/usr/bin/env bash
# Copyright (c) 2026, the Flutter Agent Harness authors.
# Use of this source code is governed by a MIT license that can be found
# in the LICENSE file.
#
# release_dedupe_check.sh — the gh-1625 release-dedupe pre-check, run by
# the `release-dedupe` job of .github/workflows/ci.yml.
#
# The v* tag push fires the full quality gate by design (the release
# pipeline keys on the tag; the gate runs BEFORE anything publishes);
# the `release: published` event for the SAME tag fires a second,
# identical gate — observed on v1.0.580 (push run 38687023638 in_progress,
# release run 38687023803 pending behind it on the shared ci-<ref>
# concurrency group): doubled release wall time. This check decides
# whether the release twin may skip the gate:
#
#   release event AND the NEWEST CI run for the same tag ref from the
#   `push` event within the last DEDUPE_WINDOW_SECS (default 6h — the
#   auto-release flow cuts the tag and publishes the release seconds
#   apart; the window bounds the stale-republish edge) decides:
#     success            → dedupe=true (the green twin skip, unchanged)
#     failure/cancelled  → dedupe=true TOO (gh-2830 AC9 — R6: red CI used
#                          to DOUBLE validation work: the release twin
#                          re-ran the whole ~35-40 min gate on the same,
#                          already-red tag. The twin now skips the gate
#                          legs and inherits the red verdict; its
#                          release-specific legs still run and nothing
#                          publishable ships — the publish job stays
#                          keyed on the gate legs it just skipped.
#                          Recovery is a rerun of the failed run, never a
#                          re-gate.)
#     queued/in_progress → dedupe=false (the train still runs; behind the
#                          shared ci-<ref> group the twin queues anyway)
#     → dedupe=true: every quality leg ANDs
#       needs.release-dedupe.outputs.dedupe != 'true' into its `if` and
#       skips; the release twin keeps only its release-specific legs —
#       binaries-attach (idempotent --clobber upload, last wins),
#       release-provenance signing and installer smoke; web-spa/publish
#       stay keyed on the quality-gate result and skip with it;
#   anything else (no recent push run — a release cut on an old tag, or a
#   tag the release created itself: API-created tags fire no push event;
#   or the newest run carries no usable verdict)
#     → dedupe=false: the release twin runs the full gate exactly as
#       before; that path stays the safety net (gh-1625 AC2).
#
# Fail-safe (gh-1625 AC5): dedupe defaults to false and flips only on a
# successful lookup — an `gh run list` error prints a ::warning:: and
# degrades to the full gate, never to a skipped one. The script never
# exits non-zero: a broken pre-check must not redden the run (same
# contract as gh-1551's release-pending check).
#
# Non-release arms (push/dispatch/schedule) short-circuit BEFORE any API
# call (gh-1625 AC3).
#
# Usage: release_dedupe_check.sh [output-file]   (default $GITHUB_OUTPUT)
# Contract: the output file receives EXACTLY one line `dedupe=<bool>`;
# annotations and logs go to stdout. The step maps the file into the
# job output consumed by every gate leg.
# Self-tested by scripts/release_dedupe_selftest.sh (PATH-stubbed gh);
# the workflow wiring is pinned by test/ci_release_dedupe_guard_test.dart.
# gh-2830 AC9 supersedes gh-1625 review BLOCKING #2's success-only rule
# (that rule exists nowhere in this file anymore — the newest run
# decides).
set -u

out="${1:-${GITHUB_OUTPUT:?pass an output file or run inside a step}}"
EVENT_NAME="${EVENT_NAME:-}"
tag="${GITHUB_REF_NAME:-}"
window_secs="${DEDUPE_WINDOW_SECS:-21600}" # 6h

# ISO-UTC → epoch seconds: GNU date (Linux CI) and BSD date (local macOS).
iso_to_epoch() {
  date -u -d "$1" +%s 2>/dev/null && return 0
  date -u -j -f '%Y-%m-%dT%H:%M:%SZ' "$1" +%s 2>/dev/null
}

dedupe=false
if [ "$EVENT_NAME" = "release" ]; then
  # The lookup the ticket prescribes: this workflow's runs for the tag
  # ref from the push event — conclusion-aware. gh-1625 filtered to
  # success-only (fail-closed: only a GREEN push gate deduped); gh-2830
  # AC9 re-works the decision to the NEWEST run, whatever its verdict:
  #   success           → dedupe=true (unchanged green twin skip)
  #   failure/cancelled → dedupe=true TOO (R6: red CI doubled validation
  #                       work — the twin re-ran the whole gate on the
  #                       same, already-red tag. The twin now SKIPS the
  #                       gate legs and inherits the red verdict; its
  #                       release-specific legs still run and nothing
  #                       publishable ships — the publish job stays keyed
  #                       on the gate legs it just skipped. Recovery is a
  #                       rerun of the failed run, never a re-gate.)
  #   queued/in_progress→ dedupe=false (the train still runs; behind the
  #                       shared ci-<ref> group the twin queues anyway)
  #   no recent run     → dedupe=false (the AC2 safety net, unchanged)
  # No --repo flag (gh reads GH_REPO/GITHUB_REPOSITORY on the runner).
  if ! created_list=$(gh run list \
      --workflow ci.yml \
      --branch "$tag" \
      --event push \
      --limit 20 \
      --json createdAt,conclusion,status \
      --jq '.[] | [.createdAt, (.conclusion // "-"), .status] | @tsv' 2>&1); then
    echo "::warning::gh run list failed — fail-safe: the release twin runs the full quality gate (gh-1625 AC5)"
    printf '  %s\n' "$created_list"
  else
    now=$(date -u +%s)
    cutoff=$((now - window_secs))
    newest_ts=0
    newest_state="none"
    newest_raw=""
    while IFS="$(printf '\t')" read -r created concl st; do
      [ -z "$created" ] && continue
      ts=$(iso_to_epoch "$created") || continue
      [ -z "$ts" ] && continue
      if [ "$ts" -ge "$cutoff" ] && [ "$ts" -gt "$newest_ts" ]; then
        newest_ts="$ts"
        newest_state="${concl:-none}"
        case "$st" in queued | in_progress) newest_state="running" ;; esac
        newest_raw="$created"
      fi
    done <<EOF
$created_list
EOF
    if [ "$newest_ts" -eq 0 ]; then
      echo "no push CI run for $tag within the last ${window_secs}s — the release twin runs the full quality gate (gh-1625 AC2 old-tag safety net)"
    else
      case "$newest_state" in
        success)
          echo "::notice::a GREEN push CI run for $tag already gates this tag (created $newest_raw) — the release twin skips every quality leg; binaries-attach, release-provenance and installer-smoke still run (gh-1625)"
          dedupe=true
          ;;
        failure | canceled | cancelled | timed_out | action_required | startup_failure | stale)
          echo "::notice::a RED push CI run for $tag already gates this tag (created $newest_raw, conclusion $newest_state) — the release twin skips every quality leg and INHERITS THE RED VERDICT: no re-gate on the same, already-red tag (gh-2830 AC9; R6 — red CI used to double validation work). Binaries-attach, release-provenance and installer-smoke still run; nothing publishable ships (publish stays keyed on the gate legs it just skipped). Recovery: rerun the failed run, never a re-gate."
          dedupe=true
          ;;
        running)
          echo "the push CI run for $tag is still $newest_state — dedupe=false, the twin queues behind it on the shared ci-<ref> group and runs the full gate when its turn comes"
          ;;
        *)
          echo "the newest push run for $tag carries no usable verdict ($newest_state) — dedupe=false, the full gate decides (safety net)"
          ;;
      esac
    fi
  fi
else
  echo "$EVENT_NAME arm — dedupe applies to release events only (gh-1625 AC3)"
fi

printf 'dedupe=%s\n' "$dedupe" >> "$out"
