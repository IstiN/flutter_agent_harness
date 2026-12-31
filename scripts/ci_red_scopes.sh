#!/usr/bin/env bash
# Copyright (c) 2026, the Flutter Agent Harness authors.
# Use of this source code is governed by a MIT license that can be found
# in the LICENSE file.
#
# ci_red_scopes.sh — gh-2872's scope classifier + marker writer helpers.
#
# ONE normalization table shared by both ends of the release-train circuit
# breaker:
#   - the WRITER (ci.yml ci-red-report): failed/cancelled job rows become
#     normalized scopes embedded in the hidden machine-readable marker
#     `<!-- fa-ci-red-scopes {"scopes":[...],"run":N,"jobs":[...]} -->`
#     that it appends to every issue body/comment it writes;
#   - the READER (scripts/ci_red_gate.sh): parses markers off OPEN ci-red
#     issues and, for marker-less legacy issues (#286), re-classifies the
#     human-readable "**Failed/cancelled jobs:**" line with THIS table.
#
# Canonical scope table (gh-2872 §2) — whitelist; anything else is UNKNOWN
# and blocks NOTHING (fail-open, warn — never guess a platform):
#   macos  windows  linux  web  extension  provenance  publish  quality-gate
#
# Rules (classify_row): the display NAME decides first (platform words,
# publication-path names, quality gate); runner-LABEL hints apply ONLY when
# the name is ambiguous — that is what resolves the `Build native binaries`
# matrix rows (labels self-hosted,macos-m5 / windows-latest / ubuntu-*)
# WITHOUT leaking named jobs that merely run on ubuntu (Build web SPA bundle
# stays `web`, never `linux`; E1-class leak is a test pin).
#
# Injection-safety: issue/job text is DATA — matched against fixed case
# patterns, never eval'd; every JSON hand-off goes through jq.
set -u

# Canonical whitelist, one scope per line.
whitelist() {
  printf '%s\n' macos windows linux web extension provenance publish quality-gate
}

warn() { echo "::warning::gh-2872 ci-red scopes: $1" >&2; }

# classify_row NAME [LABELS] → scope on stdout; empty = unknown (fail-open).
classify_row() {
  local name labels scope=''
  name="$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]')"
  labels="$(printf '%s' "${2:-}" | tr '[:upper:]' '[:lower:]')"
  case "$name" in
    # Platform words first — the gh-2718 mac set shapes, the installer,
    # the CLI tarball rows named in issue bodies.
    *macos*) scope=macos ;;
    *windows*) scope=windows ;;
    *linux*) scope=linux ;;
    *"web spa"* | *web-spa*) scope=web ;;
    *extension*) scope=extension ;;
    # Publication path (gh-2872 §2 rows provenance/publish).
    *"sign release checksums"* | *release-provenance*) scope=provenance ;;
    *"publish to pub.dev"* | *"advance vpinned"* | *"installer smoke"*)
      scope=publish
      ;;
    *"quality gate"*) scope=quality-gate ;;
    *)
      # Label hints ONLY for genuinely ambiguous matrix display names
      # (docs/ci.md, SEL-2): the `Build native binaries` rows share one
      # static name across os-matrix runners, so their labels decide.
      # Every other unmatched name stays unknown — fail-open (gh-2872 §2:
      # unknown scopes never block anything; never guess a platform from
      # the runner a watchdog/telemetry/test flake happened to land on).
      case "$name" in
        *"build native binaries"*)
          case "$labels" in
            *macos*) scope=macos ;;
            *windows*) scope=windows ;;
            *ubuntu* | *linux*) scope=linux ;;
          esac
          ;;
      esac
      ;;
  esac
  printf '%s' "$scope"
}

# rows-to-scopes — stdin: JSON array of {n: displayName, l: labels (string
# comma-joined or array)}. stdout: JSON array of unique whitelisted scopes
# (sorted). Unknown rows contribute nothing.
rows_to_scopes() {
  local scopes
  scopes="$(jq -r --unbuffered '.[] | (.n // "") + "\t" + (if (.l|type)=="array" then (.l|join(",")) else (.l // "" | tostring) end)' 2>/dev/null |
    while IFS="$(printf '\t')" read -r n l; do
      classify_row "$n" "$l"
      printf '\n'
    done)"
  _scopes_json "$scopes"
}

# names-to-scopes — stdin: one job display name per line (the legacy
# fallback input shape: the "**Failed/cancelled jobs:**" list). Same output
# contract as rows-to-scopes.
names_to_scopes() {
  local scopes=''
  local line
  while IFS= read -r line; do
    scopes="$scopes$(classify_row "$line")"$'\n'
  done
  _scopes_json "$scopes"
}

# Assemble a deduped sorted JSON array from a newline list, warning on
# entries outside the whitelist (never happens for classify_row output —
# pinned so a future rule edit cannot smuggle a scope in).
_scopes_json() {
  local list="$1" out='' s
  while IFS= read -r s; do
    [ -n "$s" ] || continue
    if whitelist | grep -qxF "$s"; then
      case "$(printf '%s' "$out" | grep -cxF "$s")" in
        0) out="$out$s"$'\n' ;;
      esac
    else
      warn "classifier produced non-whitelisted scope '$s' — dropped"
    fi
  done <<<"$list"
  printf '%s' "$out" | jq -Rcn '[inputs | select(length>0)]'
}

# filter-scopes JSON_ARRAY — whitelist filter for marker payloads read back
# off issues (E7: no arbitrary issue text becomes a scope). Malformed input
# ⇒ empty array + warning, rc 0 (the reader never reddens on it).
filter_scopes() {
  local input="${1:-[]}"
  if ! printf '%s' "$input" |
    jq -e 'type == "array" and all(.[]; type == "string")' >/dev/null 2>&1; then
    warn "malformed scope marker payload — ignored: $input"
    printf '[]'
    return 0
  fi
  local out='' s
  while IFS= read -r s; do
    [ -n "$s" ] || continue
    if whitelist | grep -qxF "$s"; then
      case "$(printf '%s' "$out" | grep -cxF "$s")" in
        0) out="$out$s"$'\n' ;;
      esac
    else
      warn "non-whitelisted scope '$s' in a ci-red marker — ignored"
    fi
  done < <(printf '%s' "$input" | jq -r '.[]' 2>/dev/null)
  printf '%s' "$out" | jq -Rcn '[inputs | select(length>0)]'
}

# marker SCOPES_JSON RUN_ID JOBS_JSON → the hidden marker line.
# RUN_ID must be an integer (defensive: non-integer ⇒ 0); JOBS_JSON is the
# failed-display-name array for humans reading the issue.
marker() {
  local scopes="${1:-[]}" run="${2:-0}" jobs="${3:-[]}"
  case "$run" in
    '' | *[!0-9]*) run=0 ;;
  esac
  jq -en --argjson s "$scopes" --argjson r "$run" --argjson j "$jobs" \
    '{scopes: $s, run: $r, jobs: $j}' >/dev/null 2>&1 || {
    warn 'invalid marker arguments — refusing to write a marker'
    return 1
  }
  local payload
  payload="$(jq -cn --argjson scopes "$scopes" --argjson run "$run" \
    --argjson jobs "$jobs" '{scopes: $scopes, run: $run, jobs: $jobs}')"
  printf '<!-- fa-ci-red-scopes %s -->' "$payload"
}

case "${1:-}" in
  whitelist) whitelist ;;
  classify-row) classify_row "${2:-}" "${3:-}" ;;
  rows-to-scopes)
    if [ -n "${2:-}" ]; then rows_to_scopes <<<"$2"; else rows_to_scopes; fi
    ;;
  names-to-scopes)
    if [ -n "${2:-}" ]; then names_to_scopes <<<"$2"; else names_to_scopes; fi
    ;;
  filter-scopes) filter_scopes "${2:-[]}" ;;
  marker) shift; marker "$@" ;;
  *)
    echo "usage: ci_red_scopes.sh whitelist|classify-row NAME [LABELS]|rows-to-scopes|names-to-scopes|filter-scopes JSON|marker SCOPES RUN JOBS" >&2
    exit 64
    ;;
esac
