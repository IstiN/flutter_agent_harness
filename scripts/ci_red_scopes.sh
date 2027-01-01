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

# is-trusted-author LOGIN ASSOCIATION — gh-2893 §Security (CWE-287): a
# `fa-ci-red-scopes` marker (especially `mode:"replace"`) may only ever be
# honored when its AUTHOR is machine-trusted: the two repo bots that write
# them (ci-red-report runs on github.token ⇒ github-actions[bot]; the SM
# factory runs as dmtools-factory-bot[bot]), or a repository OWNER/MEMBER.
# Everything else (NONE / CONTRIBUTOR commenters) is untrusted — their
# markers can neither add nor clear a block. Exit 0 = trusted, 1 = not.
# FAIL-CLOSED (gh-2893 review): a source with BOTH author fields absent is
# untrusted — the trust control never defaults to "honored" (a real gh
# comment always carries login AND association; synthetic fixtures pass
# trust explicitly via the active-scopes per-entry `trusted` flag).
is_trusted_author() {
  local login="$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]')"
  local assoc="$(printf '%s' "${2:-}" | tr '[:upper:]' '[:lower:]')"
  case "$login" in
    'github-actions[bot]' | 'dmtools-factory-bot[bot]') return 0 ;;
  esac
  case "$assoc" in
    owner | member) return 0 ;;
  esac
  return 1
}

# active-scopes — stdin: a chronological JSON array of marker entries
#   [{"p": "<payload inner text>", "at": "<iso ts|empty>", "trusted": bool}]
# gh-2893: the ONE replace-aware marker fold shared by the gate reader
# (scripts/ci_red_gate.sh) and the green-recovery reconciler
# (scripts/ci_red_reconcile.sh).
#   - untrusted entries are skipped ENTIRELY (no mode effect, no timestamp
#     update — AC5 impossible-by-construction);
#   - default mode is "union" (accumulate); `mode:"replace"` snapshots the
#     accumulated set to the payload's scopes (a later union re-widens);
#   - malformed payloads warn and are skipped (P-3 parity);
#   - `at` values must be chronological (body first, then comments in API
#     order — both are ascending in practice); last_at = the newest
#     PROCESSED marker timestamp (null when none).
# stdout: {"scopes":[...],"last_at":iso|null,"has_replace":bool}
active_scopes() {
  local entries count i payload at trusted mode acc='[]' last='' \
    has_replace=false scopes
  entries="$(cat)"
  if ! printf '%s' "$entries" |
    jq -e 'type == "array"' >/dev/null 2>&1; then
    warn 'active-scopes: non-array entries payload — ignored'
    printf '{"scopes":[],"last_at":null,"has_replace":false}'
    return 0
  fi
  count="$(printf '%s' "$entries" | jq 'length')"
  i=0
  while [ "$i" -lt "$count" ]; do
    trusted="$(printf '%s' "$entries" | jq -r ".[$i].trusted // false")"
    at="$(printf '%s' "$entries" | jq -r ".[$i].at // \"\"")"
    payload="$(printf '%s' "$entries" | jq -r ".[$i].p // \"\"")"
    i=$((i + 1))
    # Untrusted entries never touch the fold — not the scopes, not the
    # timestamp (AC5: a spoofed replace-to-empty must not unblock).
    [ "$trusted" = "true" ] || continue
    [ -n "$payload" ] || continue
    if ! printf '%s' "$payload" | jq -e 'type == "object"' >/dev/null 2>&1; then
      warn "malformed scope marker payload — ignored"
      continue
    fi
    mode="$(printf '%s' "$payload" | jq -r '.mode // "union"')"
    scopes="$(filter_scopes "$(printf '%s' "$payload" |
      jq -c '.scopes // empty' 2>/dev/null || printf '[]')")"
    if [ "$mode" = "replace" ]; then
      acc="$scopes"
      has_replace=true
    else
      acc="$(printf '%s\n%s' "$acc" "$scopes" |
        jq -sc 'add | unique' 2>/dev/null)"
      [ -n "$acc" ] || acc='[]'
    fi
    [ -n "$at" ] && last="$at"
  done
  jq -n --argjson scopes "$acc" --argjson hr "$has_replace" \
    --arg last "$last" \
    '{scopes: $scopes, last_at: (if $last == "" then null else $last end),
      has_replace: $hr}'
}

# classify-failures ROWS_JSON — gh-2893 AC4: the deterministic
# code-vs-infra/queue router for the ci-red-report writer. ROWS is the
# failed/cancelled job rows of ONE red run:
#   [{"n": displayName, "l": labels, "c": conclusion, "s": failedStepCount}]
# Routing (per row):
#   infra-or-queue — a pure wait/queue/signing timeout: `cancelled` with
#     ZERO failed steps (queue starvation / runner loss / GitHub 5xx —
#     nothing executed and failed), or a name matching the known wait-leg
#     shapes (the v1.0.929 incident: the pre-stage wait and the gh-2718
#     completeness gate fail when the BOUNDED WAIT expires; ci-sign
#     provisioning) even when concluded `failure`;
#   code-defect  — every other red row (compilation, tests, gates: all
#     jobs ran and failed deterministically).
# Issue-level routing: ANY code-defect row ⇒ code-defect (the dev agent
# works the regression; the infra rows are named in the body anyway).
# stdout: {"class":"code-defect"|"infra-or-queue"|"none",
#          "assign_dev":bool,"infra":[names],"code":[names]}
classify_failures() {
  local rows count i n c s row_class infra_list='' code_list='' class
  rows="${1:-}"
  [ -n "$rows" ] || rows='[]'
  if ! printf '%s' "$rows" | jq -e 'type == "array"' >/dev/null 2>&1; then
    warn 'classify-failures: non-array rows payload — treated as empty'
    rows='[]'
  fi
  count="$(printf '%s' "$rows" | jq 'length')"
  i=0
  while [ "$i" -lt "$count" ]; do
    n="$(printf '%s' "$rows" | jq -r ".[$i].n // \"\"" |
      tr '[:upper:]' '[:lower:]')"
    c="$(printf '%s' "$rows" | jq -r ".[$i].c // \"\"")"
    s="$(printf '%s' "$rows" | jq -r ".[$i].s // 0")"
    case "$s" in
      '' | *[!0-9]*) s=0 ;;
    esac
    i=$((i + 1))
    row_class='code-defect'
    if [ "$c" = 'cancelled' ] && [ "$s" -eq 0 ]; then
      # cancelled with nothing failed = queue/wait/runner loss, not code
      row_class='infra-or-queue'
    fi
    case "$n" in
      # the bounded-wait shapes (gh-2718 set, v1.0.929 incident) and the
      # ci-sign provisioning leg: timeouts of host state, zero Dart lines
      *'pre-stage wait'* | *'app set on the release'* | *'provision signing'*)
        row_class='infra-or-queue'
        ;;
    esac
    if [ "$row_class" = 'infra-or-queue' ]; then
      infra_list="$infra_list$(printf '%s' "$rows" | jq -r ".[$((i - 1))].n // \"\"")"$'\n'
    else
      code_list="$code_list$(printf '%s' "$rows" | jq -r ".[$((i - 1))].n // \"\"")"$'\n'
    fi
  done
  if [ -n "$(printf '%s' "$code_list" | tr -d '[:space:]')" ]; then
    class='code-defect'
  elif [ -n "$(printf '%s' "$infra_list" | tr -d '[:space:]')" ]; then
    class='infra-or-queue'
  else
    class='none'
  fi
  jq -n \
    --arg class "$class" \
    --argjson assign_dev "$( [ "$class" = 'code-defect' ] && printf true || printf false )" \
    --argjson infra "$(printf '%s' "$infra_list" |
      jq -Rcn '[inputs | select(length>0)]')" \
    --argjson code "$(printf '%s' "$code_list" |
      jq -Rcn '[inputs | select(length>0)]')" \
    '{class: $class, assign_dev: $assign_dev, infra: $infra, code: $code}'
}

# green-scopes ROWS_JSON — gh-2893 AC1/AC2: the scopes PROVEN green by one
# run. ROWS covers ALL jobs of the run:
#   [{"n": displayName, "l": labels, "c": conclusion}]
# A scope is green iff at least one of its jobs concluded `success` and
# EVERY CONCLUDED job classified into it concluded `success` — a leg
# skipped by the circuit breaker (or failed) disqualifies the scope:
# skipped ≠ green, never self-heal on skipped. Jobs still RUNNING/PENDING
# (empty conclusion) are NEUTRAL — the reconciler may trail a sibling
# branch of the run (the canonical dispatch-flow proof is the BUILD jobs
# per the ticket's proof table) without waiting for every downstream
# attach leg; a pending job proves nothing and blocks nothing. Unknown-
# name rows contribute nothing (fail-open).
# stdout: sorted unique JSON array of whitelisted scopes.
green_scopes() {
  local rows count i n l c scope ok='' bad=''
  rows="${1:-}"
  [ -n "$rows" ] || rows='[]'
  if ! printf '%s' "$rows" | jq -e 'type == "array"' >/dev/null 2>&1; then
    warn 'green-scopes: non-array rows payload — treated as empty'
    rows='[]'
  fi
  count="$(printf '%s' "$rows" | jq 'length')"
  i=0
  while [ "$i" -lt "$count" ]; do
    n="$(printf '%s' "$rows" | jq -r ".[$i].n // \"\"")"
    l="$(printf '%s' "$rows" | jq -r ".[$i].l // \"\"")"
    c="$(printf '%s' "$rows" | jq -r ".[$i].c // \"\"")"
    i=$((i + 1))
    scope="$(classify_row "$n" "$l")"
    [ -n "$c" ] || continue # pending/queued jobs are neutral
    case "$c" in
      success)
        case "$(printf '%s' "$ok" | grep -cxF "$scope")" in
          0) ok="$ok$scope"$'\n' ;;
        esac
        ;;
      *) bad="$bad$scope"$'\n' ;;
    esac
  done
  local green=''
  while IFS= read -r scope; do
    [ -n "$scope" ] || continue
    case "$(printf '%s' "$bad" | grep -cxF "$scope")" in
      0) green="$green$scope"$'\n' ;;
    esac
  done <<<"$ok"
  printf '%s' "$green" | jq -Rcn '[inputs | select(length>0)]' |
    jq -c 'sort'
}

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

# marker SCOPES_JSON RUN_ID JOBS_JSON [MODE] → the hidden marker line.
# RUN_ID must be an integer (defensive: non-integer ⇒ 0); JOBS_JSON is the
# failed-display-name array for humans reading the issue. MODE (gh-2893):
# "union" (default — payload shape unchanged, gh-2872 back-compat) or
# "replace" — the payload carries v:2 + mode:"replace" and snapshots the
# issue's blocked scopes (written ONLY by ci_red_reconcile.sh).
marker() {
  local scopes="${1:-[]}" run="${2:-0}" jobs="${3:-[]}" mode="${4:-union}"
  case "$run" in
    '' | *[!0-9]*) run=0 ;;
  esac
  case "$mode" in
    replace)
      jq -en --argjson s "$scopes" --argjson r "$run" --argjson j "$jobs" \
        '{v: 2, mode: "replace", scopes: $s, run: $r, jobs: $j}' \
        >/dev/null 2>&1 || {
        warn 'invalid marker arguments — refusing to write a marker'
        return 1
      }
      local payload
      payload="$(jq -cn --argjson scopes "$scopes" --argjson run "$run" \
        --argjson jobs "$jobs" \
        '{v: 2, mode: "replace", scopes: $scopes, run: $run, jobs: $jobs}')"
      ;;
    *)
      jq -en --argjson s "$scopes" --argjson r "$run" --argjson j "$jobs" \
        '{scopes: $s, run: $r, jobs: $j}' >/dev/null 2>&1 || {
        warn 'invalid marker arguments — refusing to write a marker'
        return 1
      }
      local payload
      payload="$(jq -cn --argjson scopes "$scopes" --argjson run "$run" \
        --argjson jobs "$jobs" '{scopes: $scopes, run: $run, jobs: $jobs}')"
      ;;
  esac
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
  active-scopes)
    if [ -n "${2:-}" ]; then printf '%s' "$2" | active_scopes; else active_scopes; fi
    ;;
  classify-failures)
    # gh-2893 review 🚨: the ci.yml ci-red-report feeds the rows via STDIN
    # (`printf '%s' "$rows" | ... classify-failures`) — accept both the
    # argument and the stdin shapes, mirroring active-scopes above.
    if [ -n "${2:-}" ]; then classify_failures "$2"; else classify_failures "$(cat)"; fi
    ;;
  green-scopes) green_scopes "${2:-}" ;;
  is-trusted-author) is_trusted_author "${2:-}" "${3:-}" ;;
  *)
    echo "usage: ci_red_scopes.sh whitelist|classify-row NAME [LABELS]|rows-to-scopes|names-to-scopes|filter-scopes JSON|marker SCOPES RUN JOBS [replace]|active-scopes|classify-failures ROWS|green-scopes ROWS|is-trusted-author LOGIN ASSOC" >&2
    exit 64
    ;;
esac
