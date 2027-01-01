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
  --limit 100 --json number,body,author 2>&1)"; then
  fail_open "open ci-red issue listing failed: $issues_json"
fi
if ! printf '%s' "$issues_json" | jq -e 'type == "array"' >/dev/null 2>&1; then
  fail_open "issue listing returned non-array payload: $issues_json"
fi

# issue_scopes NUMBER BODY AUTHOR_LOGIN AUTHOR_ASSOC — gh-2893: the
# replace-aware, author-gated successor of the gh-2872 union fold. Builds
# the chronological marker-entry list (body first, then comments in API
# order), folds it with `ci_red_scopes.sh active-scopes` (union default,
# `mode:"replace"` snapshot, untrusted authors skipped ENTIRELY — AC5),
# then unions the LEGACY body fallback ONLY when no trusted replace marker
# exists (a reconcile narrowing supersedes the stale report body). Prints
# the sorted unique newline scope list; sets _HAS_REPLACE (true/false).
issue_scopes() {
  local n="$1" body="$2" login="$3" assoc="$4" entries='[]' payload \
    comment_rows c_login c_assoc c_at found='' active has_replace \
    legacy_jobs names scopes
  _HAS_REPLACE=false
  if bash "$scopes_sh" is-trusted-author "$login" "$assoc"; then
    while IFS= read -r payload; do
      [ -n "$payload" ] || continue
      entries="$(printf '%s' "$entries" | jq -cn --argjson e "$entries" \
        --arg p "$payload" --arg at '' \
        '$e + [{p: $p, at: $at, trusted: true}]')"
    done <<EOF_MARKERS
$(printf '%s' "$body" | sed -n 's/.*<!-- fa-ci-red-scopes \(.*\) -->.*/\1/p')
EOF_MARKERS
  fi
  # Marker hunt continues in the comments ALWAYS (not only when the body
  # was marker-less): the writer's dedupe contract comments every further
  # red train onto the FIRST open ci-red issue — whose body already
  # carries a marker — so a second platform's blocker can only ever
  # arrive as a comment (P-1/P-2, AC1/E2). gh-2893: each comment carries
  # its author (login + association) — untrusted commenters' markers are
  # skipped entirely (AC5), and every processed comment feeds the fold
  # chronologically (replace narrows, later unions re-widen).
  if ! comment_rows="$(gh api --paginate "repos/$repo/issues/$n/comments" \
    2>&1 | jq -c '.[] | {p: (.body // ""), at: (.created_at // ""), login: (.user.login // ""), assoc: (.author_association // "")}' 2>/dev/null)"; then
    # Any read error is an infrastructure failure: bubble to fail-open.
    fail_open "comment listing for #$n failed"
  fi
  while IFS= read -r comment_row; do
    [ -n "$comment_row" ] || continue
    c_login="$(printf '%s' "$comment_row" | jq -r '.login // ""')"
    c_assoc="$(printf '%s' "$comment_row" | jq -r '.assoc // ""')"
    c_at="$(printf '%s' "$comment_row" | jq -r '.at // ""')"
    if ! bash "$scopes_sh" is-trusted-author "$c_login" "$c_assoc"; then
      continue
    fi
    while IFS= read -r payload; do
      [ -n "$payload" ] || continue
      entries="$(printf '%s' "$entries" | jq -cn --argjson e "$entries" \
        --arg p "$payload" --arg at "$c_at" \
        '$e + [{p: $p, at: $at, trusted: true}]')"
    done <<EOF_C2
$(printf '%s' "$comment_row" | jq -r '.p // ""' |
  sed -n 's/.*<!-- fa-ci-red-scopes \(.*\) -->.*/\1/p')
EOF_C2
  done <<EOF_COMMENTS
$comment_rows
EOF_COMMENTS
  active="$(bash "$scopes_sh" active-scopes <<<"$entries")"
  found="$(printf '%s' "$active" | jq -r '.scopes[]?' 2>/dev/null)"
  has_replace="$(printf '%s' "$active" | jq -r '.has_replace // false')"
  [ "$has_replace" = "true" ] && _HAS_REPLACE=true
  # Legacy fallback (gh-2872 §1, AC2) — unioned with the markers UNLESS a
  # trusted replace marker superseded the issue state (gh-2893: the
  # reconciler's narrowing snapshot is the freshest trusted truth; the
  # historical report body text must not resurrect cleared scopes).
  # Unknown names contribute nothing (fail-open).
  if [ "$_HAS_REPLACE" != "true" ]; then
    legacy_jobs="$(printf '%s' "$body" |
      sed -n 's/^\*\*Failed\/cancelled jobs:\*\* //p' | head -1)"
    if [ -n "$legacy_jobs" ]; then
      names="$(printf '%s' "$legacy_jobs" |
        sed 's/ \[failure\]//g; s/ \[cancelled\]//g; s/, /\n/g; s/^ *//; s/ *$//')"
      scopes="$(printf '%s\n' "$names" |
        bash "$scopes_sh" names-to-scopes 2>/dev/null || printf '[]')"
      [ "$scopes" != "[]" ] &&
        found="$found$(printf '%s' "$scopes" | jq -r '.[]' 2>/dev/null)"$'\n'
    fi
  fi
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
  author_login="$(printf '%s' "$issues_json" |
    jq -r --argjson i "$i" '.[$i].author.login // ""')"
  # gh-2893 review ⚠️: body-marker trust needs the author ASSOCIATION too
  # (`gh issue list --json` carries no authorAssociation) — fetch it per
  # issue exactly like the reconciler does, so an OWNER/MEMBER-authored
  # issue body blocks like its comments do (the trust surfaces agree).
  # A fetch failure degrades to login-only trust (under-blocking is
  # fail-open-safe) — never reddens the gate.
  issue_assoc=''
  if issue_meta="$(gh api "repos/$repo/issues/$n" 2>&1)"; then
    issue_assoc="$(printf '%s' "$issue_meta" |
      jq -r 'if type == "object" then (.author_association // "") else "" end' 2>/dev/null)"
  else
    warn "issue #$n association fetch failed — body markers fall back to bot-login-only trust: $issue_meta"
  fi
  iss_scopes="$(issue_scopes "$n" "$body" "$author_login" "$issue_assoc")"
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
