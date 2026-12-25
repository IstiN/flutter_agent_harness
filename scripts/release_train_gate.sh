#!/usr/bin/env bash
# Copyright (c) 2026, the Flutter Agent Harness authors.
# Use of this source code is governed by a MIT license that can be found
# in the LICENSE file.
#
# release_train_gate.sh — gh-2830's duplicate-train short-circuit, run by
# ci.yml's `release-pending` pre-check on TAG-PUSH and RELEASE arms (E5:
# one tag train per sha, enforced inside the train itself).
#
# Verified RCA (2026-12-25, the v1.0.909 incident): the second tag on
# 26946bbf was minted by a `gh release create` on a nonexistent tag — a
# manual/API vector NO repo-side script runs before. The only hook that
# can stop such a train is the train itself: this gate detects a
# DUPLICATE tag — an OLDER v* tag dereferencing to the SAME commit whose
# push train already ran (any conclusion) or is still running — and
# short-circuits the run: `pending=false`, every leg green-skips in
# seconds with an explicit notice naming the older tag and its train
# state. The tag itself stays (this card never deletes tags); the
# DUPLICATE TRAIN is what must not run.
#
# Contract (mirrors release_dedupe_check.sh):
#   Output file receives exactly one line `pending=<bool>`; annotations
#   and logs go to stdout. NEVER exits non-zero — a broken pre-check must
#   not redden the run. Fail-OPEN: an API error, an unreadable sha, or an
#   older same-sha tag with NO train at all (API-minted lightweight tag,
#   the v0.1.408 class) yields pending=true — the full gate runs as the
#   safety net. Non-tag arms short-circuit BEFORE any API call.
#
# Bounds: only the 5 newest OLDER semver tags are resolved (the duplicate
# is by construction the immediately-previous tag; unbounded tag graphs
# must not turn the pre-check into a crawl).
set -u

out="${1:-${GITHUB_OUTPUT:?pass an output file or run inside a step}}"
EVENT_NAME="${EVENT_NAME:-}"
tag="${GITHUB_REF_NAME:-}"
this_sha="${GITHUB_SHA:-}"
repo="${GITHUB_REPOSITORY:-${GH_REPO:-}}"

# Non-tag arms: the schedule/dispatch/branch-push train shapes never
# duplicate a sha by construction (the schedule arm cuts at origin/main
# through auto_release's own AC4 guard).
is_tag=false
case "$EVENT_NAME" in
  push)
    case "$tag" in
      v[0-9]*.[0-9]*.[0-9]*) is_tag=true ;;
    esac
    ;;
  release) [ -n "$tag" ] && is_tag=true ;;
esac
if [ "$is_tag" != "true" ]; then
  echo "${EVENT_NAME:-<none>} arm (${tag:-no ref}) — the duplicate-train gate applies to tag pushes and release events only (gh-2830)"
  printf 'pending=true\n' >> "$out"
  exit 0
fi

fail_open() { # $1 = why
  echo "::warning::gh-2830 release-train gate: $1 — fail-open, the full gate runs" >&2
  printf 'pending=true\n' >> "$out"
  exit 0
}

[ -n "$repo" ] || fail_open "no GITHUB_REPOSITORY/GH_REPO set"
[ -n "$this_sha" ] || fail_open "no GITHUB_SHA on this run"

# The 5 newest OLDER semver tags (newest first). POSIX-portable numeric
# compare against THIS tag's version (no `sort -V` on BSD hosts).
this_v="${tag#v}"
if ! tags_raw="$(gh api "repos/$repo/tags" --paginate --jq '.[].name' 2>&1)"; then
  fail_open "tag listing failed: $tags_raw"
fi
older_tags="$(printf '%s\n' "$tags_raw" | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | grep -vxF "$tag" \
  | tr -d v | sort -t. -k1,1n -k2,2n -k3,3n | while IFS=. read -r a b c; do
      ta="${this_v%%.*}"; rest="${this_v#*.}"; tb="${rest%%.*}"; tc="${rest#*.}"
      if [ "$a" -lt "$ta" ] || { [ "$a" -eq "$ta" ] && { [ "$b" -lt "$tb" ] || { [ "$b" -eq "$tb" ] && [ "$c" -lt "$tc" ]; }; }; }; then
        echo "v$a.$b.$c"
      fi
    done | tail -5 | tac)"
case "$older_tags" in
  *fatal*|*"API failure"*|*"Not Found"*) fail_open "tag listing failed: $older_tags" ;;
esac

for cand in $older_tags; do
  if ! cand_commit="$(gh api "repos/$repo/commits/$cand" --jq '.sha' 2>&1)"; then
    fail_open "commit lookup for $cand failed: $cand_commit"
  fi
  case "$cand_commit" in
    *fatal*|*"Not Found"*|"") fail_open "commit lookup for $cand failed: $cand_commit" ;;
  esac
  [ "$cand_commit" != "$this_sha" ] && continue
  # Same sha: is there a train on the candidate tag?
  if ! train_json="$(gh run list --repo "$repo" --workflow ci.yml \
      --branch "$cand" --event push --limit 1 \
      --json status,conclusion 2>&1)"; then
    fail_open "train lookup for $cand failed: $train_json"
  fi
  state="$(printf '%s' "$train_json" | jq -r 'if length == 0 then "none" else (.[0].status // "unknown") + "/" + (.[0].conclusion // "-") end' 2>/dev/null || echo unreadable)"
  if [ "$state" != "none" ]; then
    case "$state" in
      queued/* | in_progress/*) human="IN FLIGHT" ;;
      */failure | */cancelled | */canceled | */timed_out | */action_required | */startup_failure | */stale) human="RED ($state)" ;;
      *) human="$state" ;;
    esac
    echo "::notice::gh-2830: $tag is a DUPLICATE of $cand — the same sha (${this_sha:0:12}) already has a train ($human). This run short-circuits: no second train, no re-gate, no re-attach (E5: one tag train per sha). The tag object stays; recovery rides the existing train."
    printf 'pending=false\n' >> "$out"
    exit 0
  fi
done

echo "no older same-sha tag with an existing train — $tag is a normal train, the gate runs (gh-2830 E5)"
printf 'pending=true\n' >> "$out"
exit 0
