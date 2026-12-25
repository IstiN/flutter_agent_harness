#!/usr/bin/env bash
# Daily auto-publish plan gate (issue #161): change detection + version
# derivation for the daily-publish.yml «Detect main movement and derive
# versions» step. Extracted verbatim from the inline step so the gate is
# shell-harness testable (test/release_flow_race_test.dart), plus the
# gh-1192 release-unresolved re-arm.
#
# Baseline = last green run that exercised ALL legs. A single-leg green
# dispatch (legs=pubdev inject smoke etc.) must NOT advance the baseline —
# otherwise the next scheduled run would skip the legs that never ran for
# that sha.
#
# gh-1192 (review thread 1): a release-in-flight pubdev leg exits 0, so
# that daily goes GREEN — and becomes the new baseline AT THE BUMP'S sha.
# If main then stays quiet (quiet evening/weekend — pushes are the only
# thing that moves main here), every later daily would skip all legs:
# AC1's «the next scheduled daily re-verifies» and the failed-run
# `gh run rerun --failed` recovery would stall until an unrelated push.
# So when the baseline says skip, the gate still forces the legs while
# the LATEST TAG's version is NOT served by pub.dev (gh-1522: the committed
# pubspec is the 0.0.0-dev placeholder; the tag is the version) — the
# release is unresolved and verification/recovery must re-arm, independent
# of the baseline. A failed pub.dev read fails OPEN (the baseline decision
# stands): an API outage must not force daily legs on its own.
set -euo pipefail

repo="${GITHUB_REPOSITORY}"
out="${GITHUB_OUTPUT:?GITHUB_OUTPUT must be set}"

last_green=$(gh run list --repo "$repo" --workflow daily-publish.yml \
  --branch main --status success --limit 15 \
  --json headSha,event,displayTitle \
  --jq '[.[] | select(.event == "schedule" or (.event == "workflow_dispatch" and (.displayTitle | contains("(all)"))))][0].headSha // empty')
head=$(git rev-parse origin/main)
echo "last green daily: ${last_green:-<none>} — main: $head"

# ── gh-2830: the publication gate — the head's CI verdict decides FIRST ────
# AC3/IT-red-head-daily-6: a plan on a red/pending/unknown head exports
# changed=false — ZERO legs dispatch and the run stays green-neutral with
# a loud notice (run 51730746141's shape: three legs dispatched from a
# head whose train had already gone red 66 minutes earlier). AC8:
# head_sha is exported ALWAYS so every leg passes -f sha=<head_sha> and
# the children assert freshness (a newer head is the next tick's job).
# AC10: on an unknown verdict the gate itself files the dedup'd
# [publish-gate] issue when PUBLISH_GATE_ALARM=1 (the plan job carries
# issues: write for exactly this).
verdict=unknown
if gate_out="$(GITHUB_OUTPUT= bash "$(dirname "$0")/ci_verdict_gate.sh" "$head" \
    --channel daily-plan ${PUBLISH_GATE_ALARM:+--alarm})"; then
  verdict="$(printf '%s\n' "$gate_out" | tail -1)"
fi
case "$verdict" in
  green) : ;;
  *)
    echo "::notice::verdict gate: head $head is ${verdict:-unknown} — publication stays stopped, zero legs dispatch (gh-2830 AC3; run 51730746141 class)"
    echo "changed=false" >> "$out"
    echo "verdict=$verdict" >> "$out"
    echo "head_sha=$head" >> "$out"
    exit 0
    ;;
esac
echo "verdict gate: head $head is green — the legs may arm (gh-2830)"
echo "verdict=$verdict" >> "$out"
echo "head_sha=$head" >> "$out"

changed=true
if [ "$last_green" = "$head" ] && [ "${FORCE:-}" != "true" ]; then
  changed=false
  echo "::notice::main has not moved since the last green daily — all legs skip (green-neutral, #159)"
fi

if [ "$changed" = "false" ]; then
  # gh-1192 re-arm (gh-1522 rework): the baseline skip is only safe when
  # nothing is pending. The version under test is the LATEST TAG (the
  # committed pubspec is the 0.0.0-dev placeholder — the tag is the single
  # source of truth); local tags are correct here because the plan job
  # checks out fetch-depth 0. No tag → nothing has been released yet →
  # main movement is the only re-arm trigger (a first release IS main
  # movement, so the baseline cannot skip it).
  latest_tag=$(git tag --sort=-v:refname | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | head -1 || true)
  version="${latest_tag#v}"
  served=""
  read_ok=false
  if [ -n "$latest_tag" ]; then
    if served=$(curl -fsS --retry 3 \
        https://pub.dev/api/packages/flutter_agent_harness 2>/dev/null \
        | jq -r '.latest.version' 2>/dev/null) && [ -n "$served" ]; then
      read_ok=true
    fi
  fi
  if [ "$read_ok" = "true" ] && [ "$served" != "$version" ]; then
    changed=true
    echo "::notice::pub.dev serves $served, latest tag wants $version — release unresolved, re-arming the legs (gh-1192: a release-in-flight green must not become a skip baseline)"
  elif [ "$read_ok" = "false" ] && [ -n "$latest_tag" ]; then
    # Fail OPEN: the baseline decision stands. An API outage must not force
    # daily legs by itself — the next daily re-reads.
    echo "::warning::pub.dev API read failed — the release-unresolved re-arm (gh-1192) cannot run; keeping the baseline decision"
  fi
fi
echo "changed=$changed" >> "$out"

if [ -z "${latest_tag:-}" ]; then
  latest_tag=$(git tag --sort=-v:refname | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | head -1 || true)
fi
next_tag=v0.1.0
if [ -n "$latest_tag" ]; then
  IFS='.' read -r major minor patch <<< "${latest_tag#v}"
  next_tag="v${major}.${minor}.$((patch + 1))"
fi
{
  echo "latest_tag=${latest_tag:-none}"
  echo "next_tag=$next_tag"
  # gh-1522: kept key name (report consumers read it) — the value is the
  # latest TAG version, not a file read.
  echo "pubspec_version=${latest_tag#v}"
} >> "$out"
