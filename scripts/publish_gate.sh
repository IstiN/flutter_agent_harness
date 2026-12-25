#!/usr/bin/env bash
# Copyright (c) 2026, the Flutter Agent Harness authors.
# Use of this source code is governed by a MIT license that can be found
# in the LICENSE file.
#
# publish_gate.sh — gh-2830's child-side publication gate (AC2/AC8): the
# ONE step every publishing job's `if` consumes. Composition, in order:
#
#   0. SHA-REQUIRED (AC2/AC10) — --sha-required and no --sha ⇒ skip green
#      naming the requirement (an unjudged sha is never published; the
#      checkout's own verdict is NEVER a proxy for the build's sha).
#   1. FRESHNESS (AC8/E6) — --sha given and `git rev-parse HEAD` differs
#      ⇒ publish=skip, `::notice::skipped — head moved`, exit 0. A newer
#      head is the next tick's job, never a publication of an unjudged sha.
#   2. VERDICT (AC2) — scripts/ci_verdict_gate.sh on the ACTUAL HEAD.
#      Anything but green ⇒ publish=skip. --alarm passes through so an
#      unknown verdict files the dedup'd [publish-gate] issue (AC10).
#   3. CLAIM (AC6) — unless --force (AC10/E9: force bypasses the claim
#      probe, NEVER the verdict gate): claimed ⇒ skip green naming the
#      claim; in-flight ⇒ skip (adopt-watch owns it, AC7); intent ⇒ skip
#      (AC11: a killed producer's claim is never re-read as unclaimed);
#      unknown ⇒ PROCEED with a ::warning:: (E8: on a green verdict the
#      single-flight holder proceeds — the store's own duplicate rejection
#      and the concurrency group stay as the backstops).
#
# Outputs (with --out, or GITHUB_OUTPUT): publish=proceed|skip,
# verdict=, claim=, reason=. ALWAYS exits 0 on a decision (skip and
# proceed both) — the run stays green and explicit; only a usage error
# exits 2. The workflow job's `if` keys on publish == 'proceed', so a
# stubbed/failing gate can never let a build/submit step through.
#
# Must run INSIDE the child's checkout (reads `git rev-parse HEAD`).
set -u

usage() {
  echo "usage: publish_gate.sh --channel <name> [--sha <expected>] [--sha-required] [--tag T] [--asset a,b] [--workflow W] [--title T] [--self-run-id ID] [--force] [--alarm] [--out F]" >&2
  exit 2
}

channel=""; want_sha=""; tag=""; assets=""; workflow=""; title=""; self_run_id=""
force=0; alarm=0; sha_required=0; out_file=""
while [ $# -gt 0 ]; do
  case "$1" in
    --channel) channel="$2"; shift 2 ;;
    --sha) want_sha="$2"; shift 2 ;;
    --sha-required) sha_required=1; shift ;;
    --tag) tag="$2"; shift 2 ;;
    --asset) assets="$2"; shift 2 ;;
    --workflow) workflow="$2"; shift 2 ;;
    --title) title="$2"; shift 2 ;;
    --self-run-id) self_run_id="$2"; shift 2 ;;
    --force) force=1; shift ;;
    --alarm) alarm=1; shift ;;
    --out) out_file="$2"; shift 2 ;;
    *) usage ;;
  esac
done
[ -n "$channel" ] || usage
[ -n "$out_file" ] || out_file="${GITHUB_OUTPUT:-}"

here="$(cd "$(dirname "$0")" && pwd)"

emit() { # $1 publish, $2 verdict, $3 claim, $4 reason
  if [ -n "$out_file" ]; then
    printf 'publish=%s\n' "$1" >> "$out_file"
    printf 'verdict=%s\n' "$2" >> "$out_file"
    printf 'claim=%s\n' "$3" >> "$out_file"
    printf 'reason=%s\n' "$4" >> "$out_file"
  fi
}

# 0 — sha-required (AC2/AC10, PR-rework): the caller publishes a SPECIFIC
# sha (e.g. release-appstore's build under `version`). Without it there is
# no verdict to judge — and judging the CHECKOUT would be the R7 bug the
# card exists to kill (main's tip happens to be green ⇒ a build from a
# never-judged sha proceeds). Skip green with the notice naming the
# requirement; `--force` cannot bypass this (it skips the CLAIM probe
# only, E9 — force cannot invent a sha either).
if [ "$sha_required" -eq 1 ] && [ -z "$want_sha" ]; then
  echo "::notice::publish_gate: skipped — sha-required: no judged sha given (pass the build's head sha so its CI verdict can be gated; an unjudged sha is never published — gh-2830 AC2/AC10)"
  emit skip "unjudged" "unclaimed" "sha-required"
  exit 0
fi

# 1 — freshness (AC8): the judged sha must be the sha we would publish.
actual="$(git rev-parse HEAD 2>/dev/null)" || actual=""
if [ -n "$want_sha" ] && [ -n "$actual" ] && [ "$want_sha" != "$actual" ]; then
  echo "::notice::publish_gate: skipped — head moved (judged $want_sha, checked out $actual); a newer head is the next tick's job (gh-2830 AC8)"
  emit skip "unjudged" "unclaimed" "head-moved:$actual"
  exit 0
fi
[ -n "$actual" ] || { echo "::error::publish_gate: git rev-parse HEAD failed — cannot judge the checkout" >&2; emit skip "unjudged" "unclaimed" "no-head"; exit 0; }

# 2 — verdict gate (AC2): fail closed on anything but green.
verdict="$(GITHUB_OUTPUT= bash "$here/ci_verdict_gate.sh" "$actual" --channel "$channel" ${alarm:+--alarm} 2>/dev/null | tail -1)"
case "$verdict" in
  green) : ;;
  red)
    echo "::notice::publish_gate: skipped — CI verdict for $actual is RED; publication stays stopped (gh-2830 AC2)"
    emit skip "red" "unprobed" "verdict-red"
    exit 0
    ;;
  pending)
    echo "::notice::publish_gate: skipped — CI verdict for $actual is PENDING; a newer head is the next tick's job (gh-2830 AC2/E2)"
    emit skip "pending" "unprobed" "verdict-pending"
    exit 0
    ;;
  *)
    echo "::notice::publish_gate: skipped — CI verdict for $actual is UNKNOWN; publication stays stopped and the [publish-gate] alarm fired (gh-2830 AC10/E3)"
    emit skip "unknown" "unprobed" "verdict-unknown"
    exit 0
    ;;
esac

# 3 — claim probe (AC6), skipped entirely by --force (E9).
claim="skipped-by-force"
detail=""
if [ "$force" -eq 1 ]; then
  echo "::notice::publish_gate: force=true — the claim probe is bypassed; the verdict gate above still applies (gh-2830 AC10/E9)"
else
  # Logical channel → probe kind (the probe speaks in strategies):
  #   macos-set / windows-installer / extension → release-assets (AC6,
  #     the ci.yml:5916 asset probe, generalized);
  #   pubdev → pubdev served-version;
  #   testflight / play / appstore / anything else → workflow-run
  #     (the store channels have no read-only ASC/Play credential — open
  #     question 3 — so the claim is the producer run history + the
  #     store's own duplicate rejection, E12).
  case "$channel" in
    macos-set | windows-installer | extension) probe_kind="release-assets" ;;
    pubdev) probe_kind="pubdev" ;;
    *) probe_kind="workflow-run" ;;
  esac
  probe_args=(--channel "$probe_kind")
  [ -n "$tag" ] && probe_args+=(--tag "$tag")
  [ -n "$assets" ] && probe_args+=(--asset "$assets")
  [ -n "$workflow" ] && probe_args+=(--workflow "$workflow")
  [ -n "$title" ] && probe_args+=(--title "$title")
  [ -n "$want_sha" ] && probe_args+=(--sha "$want_sha")
  [ -n "$self_run_id" ] && probe_args+=(--self-run-id "$self_run_id")
  claim="$(bash "$here/publish_claim_probe.sh" "${probe_args[@]}" 2>/dev/null | tail -1)"
  case "$claim" in
    claimed)
      echo "::notice::publish_gate: skipped — the channel is already claimed for this tag|sha (probe verdict: claimed; gh-2830 AC6)"
      emit skip "green" "claimed" "already-published"
      exit 0
      ;;
    in-flight)
      echo "::notice::publish_gate: skipped — a producer for this (channel, sha) is already in flight; adopt-watch it, never a second dispatch (gh-2830 AC7/E4)"
      emit skip "green" "in-flight" "producer-in-flight"
      exit 0
      ;;
    intent)
      echo "::notice::publish_gate: skipped — a producer died mid-submit within the intent window; its claim is in-flight/claimed, never unclaimed (gh-2830 AC11/E10)"
      emit skip "green" "intent" "orphan-intent"
      exit 0
      ;;
    unclaimed) echo "publish_gate: channel unclaimed — proceeding as the single-flight holder" ;;
    *)
      echo "::warning::publish_gate: claim probe returned UNKNOWN ($claim) — on a GREEN verdict the holder proceeds; the store's duplicate rejection + the concurrency group are the backstops (gh-2830 E8)"
      claim="unknown"
      ;;
  esac
fi

echo "::notice::publish_gate: proceed — $actual verdict=green claim=$claim channel=$channel (gh-2830)"
emit proceed "green" "$claim" "gated-ok"
exit 0
