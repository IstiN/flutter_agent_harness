#!/usr/bin/env bash
# Copyright (c) 2026, the Flutter Agent Harness authors.
# Use of this source code is governed by a MIT license that can be found
# in the LICENSE file.
#
# ci_red_gate.sh — gh-2872's release-train circuit-breaker READER.
#
# Runs as the cheap preflight (ci.yml `ci-red-gate`, build-macos.yml /
# build-windows.yml child guards, daily-publish dispatch legs): lists the
# repo's OPEN `ci-red` issues, unions the machine-readable scope markers
# (`<!-- fa-ci-red-scopes {...} -->`, written by ci-red-report — see
# scripts/ci_red_scopes.sh) from every issue body AND comment, and applies a
# LEGACY FALLBACK for marker-less issues (#2866): the current ci-red-report
# body shape ("**Failed/cancelled jobs:** name [failure], ...") is
# re-classified with the same scope table.
#
# Contract (mirrors release_train_gate.sh):
#   - Output file ($1 or $GITHUB_OUTPUT) receives exactly one line per key:
#     blocked=<bool>, blocked_scopes=<csv>, blocked_<scope>=<bool> for every
#     whitelisted scope, publish_fail_closed=<bool>, blockers=<n:scopes,...>
#   - NEVER exits non-zero (the gate must not redden the run). The
#     `--is-blocked SCOPE` probe mode exits 0 = blocked, 1 = not blocked.
#   - Fail-OPEN (gh-2872 §3/AC6): any API/parse failure warns and outputs
#     all-false — the train attempts builds exactly as before. Only an
#     explicit valid marker (or a recognized legacy body) on an OPEN ci-red
#     issue skips a scope. Closed issues block nothing (the query is
#     state=open — E9: a human closes the issue to resume the scope).
#   - Fail-CLOSED publication (AC4/D4): ANY whitelisted blocked scope sets
#     publish_fail_closed=true — the publication/signing path and its gates
#     skip so no partial release is ever published; independent build legs
#     keep running.
#   - READ-ONLY: this script never creates or comments on issues (AC5 —
#     skipped legs are not failures; the existing blocker issue stays the
#     single tracker).
#   - Injection-safe: issue text is DATA — sed/jq fixed-pattern extraction
#     and the classifier's fixed case patterns only; never eval.
set -u

# ── ── helpers ──────────────────────────────────────────────────────────────
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
scopes_sh="$script_dir/ci_red_scopes.sh"

mode="${1:-}"
if [ "$mode" = "--is-blocked" ]; then
  shift
  probe_scope="${1:-}"
  out="$(mktemp)"
  trap 'rm -f "$out"' EXIT
else
  out="${1:-${GITHUB_OUTPUT:?pass an output file or run inside a step}}"
  : >"$out"
fi
summary_file="${GITHUB_STEP_SUMMARY:-}"
repo="${GITHUB_REPOSITORY:-${GH_REPO:-}}"

warn() { echo "::warning::gh-2872 ci-red gate: $1" >&2; }
notice() { echo "::notice::gh-2872 ci-red gate: $1"; }

emit() { # $1 key, $2 value — one line per key, never duplicated
  # Output keys are underscore-normalized (blocked_quality_gate): dashed
  # keys would need bracket syntax in the workflow needs.*.outputs wiring.
  printf '%s=%s\n' "$(printf '%s' "$1" | tr '-' '_')" "$2" >>"$out"
}

scopes_list() { bash "$scopes_sh" whitelist; }

init_fail_open_defaults() {
  emit blocked false
  emit blocked_scopes ''
  for s in $(scopes_list); do
    emit "blocked_$s" false
  done
  emit publish_fail_closed false
  emit blockers ''
}

fail_open() { # $1 = why — the AC6/E6 arm: warn, run the builds, stay green
  warn "$1 — fail-open, every scope runs (gh-2872 AC6)"
  init_fail_open_defaults
  if [ "$mode" = "--is-blocked" ]; then
    exit 1 # probe: fail-open ⇒ not blocked (never block a leg on a read error)
  fi
  exit 0
}

# ── ── discovery ────────────────────────────────────────────────────────────
[ -n "$repo" ] || fail_open "no GITHUB_REPOSITORY/GH_REPO set"

if ! issues_json="$(gh issue list --repo "$repo" --state open --label ci-red \
  --limit 100 --json number,body 2>&1)"; then
  fail_open "open ci-red issue listing failed: $issues_json"
fi
if ! printf '%s' "$issues_json" | jq -e 'type == "array"' >/dev/null 2>&1; then
  fail_open "issue listing returned non-array payload: $issues_json"
fi

# payload_scopes MARKER_PAYLOAD → newline list of whitelisted scopes from
# one `<!-- fa-ci-red-scopes {...} -->` payload; malformed payloads warn and
# yield nothing (P-3 — the other markers on the issue still apply).
payload_scopes() {
  local payload="$1" sarr scopes
  if ! sarr="$(printf '%s' "$payload" | jq -e -c '.scopes // empty' 2>/dev/null)" \
    || [ -z "$sarr" ]; then
    warn "malformed scope marker payload — ignored: $payload"
    return 0
  fi
  scopes="$(bash "$scopes_sh" filter-scopes "$sarr")"
  printf '%s' "$scopes" | jq -r '.[]' 2>/dev/null
}

# issue_scopes NUMBER BODY → newline list of whitelisted scopes for ONE open
# issue: every valid marker in body + comments, or the legacy fallback when
# the issue carries no marker anywhere.
issue_scopes() {
  local n="$1" body="$2" found='' payload comment_bodies c scopes
  while IFS= read -r payload; do
    [ -n "$payload" ] || continue
    scopes="$(payload_scopes "$payload")" || continue
    [ -n "$scopes" ] || continue
    found="$found$scopes"$'\n'
  done <<EOF_MARKERS
$(printf '%s' "$body" | sed -n 's/.*<!-- fa-ci-red-scopes \(.*\) -->.*/\1/p')
EOF_MARKERS
  # Marker hunt continues in the comments ALWAYS (not only when the body
  # was marker-less): the writer's dedupe contract comments every further
  # red train onto the FIRST open ci-red issue — whose body already
  # carries a marker — so a second platform's blocker can only ever
  # arrive as a comment (P-1/P-2, AC1/E2: union body + comment markers).
  if ! comment_bodies="$(gh api --paginate "repos/$repo/issues/$n/comments" \
    2>&1 | jq -r '.[].body // ""' 2>/dev/null)"; then
    # Any read error is an infrastructure failure: bubble to fail-open.
    fail_open "comment listing for #$n failed"
  fi
  while IFS= read -r c; do
    [ -n "$c" ] || continue
    while IFS= read -r payload; do
      [ -n "$payload" ] || continue
      scopes="$(payload_scopes "$payload")" || continue
      [ -n "$scopes" ] || continue
      found="$found$scopes"$'\n'
    done <<EOF_C2
$(printf '%s' "$c" | sed -n 's/.*<!-- fa-ci-red-scopes \(.*\) -->.*/\1/p')
EOF_C2
  done <<EOF_COMMENTS
$comment_bodies
EOF_COMMENTS
  # Legacy fallback (gh-2872 §1, AC2) — ALWAYS unioned with the markers:
  # marker-less legacy issues (#2866) classify the ci-red-report
  # failed-jobs line with the SAME table the writer uses, and an old body
  # plus newer marker comments both describe the still-open blocker.
  # Unknown names contribute nothing (fail-open).
  {
    local jobs_line names
    jobs_line="$(printf '%s' "$body" |
      sed -n 's/^\*\*Failed\/cancelled jobs:\*\* //p' | head -1)"
    if [ -n "$jobs_line" ]; then
      names="$(printf '%s' "$jobs_line" |
        sed 's/ \[failure\]//g; s/ \[cancelled\]//g; s/, /\n/g; s/^ *//; s/ *$//')"
      scopes="$(printf '%s\n' "$names" |
        bash "$scopes_sh" names-to-scopes 2>/dev/null || printf '[]')"
      [ "$scopes" != "[]" ] &&
        found="$found$(printf '%s' "$scopes" | jq -r '.[]' 2>/dev/null)"$'\n'
    fi
  }
  printf '%s' "$found" | grep -v '^$' | sort -u
}

# ── ── aggregate ────────────────────────────────────────────────────────────
blocked='' # newline-union of scopes across open issues
blockers='' # "286:macos,290:linux" — issue:scopes pairs
issue_lines='' # "- open ci-red #286 → macos" summary lines
count="$(printf '%s' "$issues_json" | jq 'length')"
i=0
while [ "$i" -lt "$count" ]; do
  n="$(printf '%s' "$issues_json" | jq -r ".[$i].number")"
  body="$(printf '%s' "$issues_json" | jq -r --argjson i "$i" '.[$i].body // ""')"
  iss_scopes="$(issue_scopes "$n" "$body")"
  if [ -n "$iss_scopes" ]; then
    blocked="$(printf '%s\n%s' "$blocked" "$iss_scopes" | grep -v '^$' | sort -u)"
    csv="$(printf '%s' "$iss_scopes" | paste -sd, -)"
    blockers="$blockers$n:$csv,"
    issue_lines="$issue_lines- open ci-red #$n → $csv"$'\n'
  fi
  i=$((i + 1))
done
blockers="${blockers%,}"

blocked_csv="$(printf '%s' "$blocked" | grep -v '^$' | paste -sd, -)"
if [ -n "$blocked" ]; then
  emit blocked true
else
  emit blocked false
fi
emit blocked_scopes "$blocked_csv"
for s in $(scopes_list); do
  # case (not `grep -q`): grep -q exits on first match and SIGPIPEs the
  # writer — noisy stderr in the run log for zero benefit.
  case "$blocked" in
    *"$s"*) emit "blocked_$s" true ;;
    *) emit "blocked_$s" false ;;
  esac
done
# Fail-closed publication (AC4): any blocked scope ⇒ the publication/signing
# path and its gates skip — never a partial release.
if [ -n "$blocked" ]; then
  emit publish_fail_closed true
else
  emit publish_fail_closed false
fi
emit blockers "$(printf '%s' "$blockers" | sed 's/|$//')"

if [ -n "$blocked" ]; then
  issue_refs="$(printf '%s' "$issue_lines" | sed -n 's/.*#\([0-9]*\).*/#\1/p' | paste -sd' ' -)"
  notice "blocked scope(s): $blocked_csv ($issue_refs) — blocked-scope legs skip with an explicit reason; independent scopes continue; release publication fail-closed until the blocker issue(s) are fixed and closed (gh-2872, docs/ci.md)"
  if [ -n "$summary_file" ]; then
    {
      printf '## ci-red circuit breaker (gh-2872)\n\n'
      printf 'blocked scope(s): %s\n\n' "$blocked_csv"
      printf '%s\n' "$issue_lines"
      printf -- '- blocked-scope legs SKIP with an explicit reason (skipped, never failed — no new ci-red issue, no comment)\n'
      printf -- '- independent scopes CONTINUE (a macOS blocker never stops Linux/Windows)\n'
      printf -- '- release publication is fail-closed: no signed/published release while a required-asset scope is blocked\n'
      printf -- '- resume: fix the root cause, then CLOSE the open ci-red issue(s) — no hidden state, no auto-unblock (docs/ci.md)\n'
    } >>"$summary_file"
  fi
fi

# ── ── probe mode ───────────────────────────────────────────────────────────
if [ "$mode" = "--is-blocked" ]; then
  if grep -q "^blocked_$probe_scope=true\$" "$out"; then
    exit 0
  fi
  exit 1
fi
exit 0
