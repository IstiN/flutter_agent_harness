#!/usr/bin/env bash
# Copyright (c) 2026, the Flutter Agent Harness authors.
# Use of this source code is governed by a MIT license that can be found
# in the LICENSE file.
#
# ci_red_reconcile.sh — gh-2893's GREEN-RECOVERY reconciler (the writer
# counterpart of the gh-2872 ci_red_gate.sh reader).
#
# Runs as the `ci-green-reconcile` leg after a push (main / v* tag) CI run
# or a standalone release-build workflow (build-macos.yml /
# build-windows.yml): for every OPEN `ci-red` issue, subtract the scopes
# PROVEN green by THIS run and either narrow the issue's blocked scopes
# (trusted `mode:"replace"` marker comment) or auto-close it (receipt
# comment + close) when nothing remains blocked.
#
# Contract (mirrors the ticket's hard invariants):
#   - Skipped ≠ Green (AC1/E9-supersede): the run's green scopes are
#     derived from its own job rows — a scope counts ONLY when at least
#     one of its jobs ran and EVERY job classified into it concluded
#     `success`. A leg skipped by ci_red_gate.sh NEVER proves green, so a
#     blocked train can never clear its own blocker.
#   - Strict recency (E1): a scope is cleared only when this run STARTED
#     (`run_started_at`, fetched, never invented) AFTER the issue's last
#     trusted red marker timestamp. A green run that started before the
#     red marker proves nothing about the newer failure.
#   - Author-gated (AC5/E2): markers are honored only from trusted
#     authors (github-actions[bot] / dmtools-factory-bot[bot] or
#     OWNER/MEMBER association — `ci_red_scopes.sh is-trusted-author`);
#     untrusted commenters can never unblock (nor block). Issues labeled
#     `pinned` or `needs-human` are human-held and never auto-closed;
#     the legacy body fallback counts only for bot-authored issues.
#   - Injection-safe: issue/comment text is DATA — fixed sed extraction,
#     every JSON hand-off through jq; never eval.
#   - Best-effort (E3): ANY GitHub API failure warns and exits 0 —
#     reconciliation must never turn a green build run red. The script
#     never exits non-zero (usage errors exit 64; `--dry-run` performs
#     every read and prints the intended writes without performing them).
set -u

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
scopes_sh="$script_dir/ci_red_scopes.sh"

repo="${GITHUB_REPOSITORY:-${GH_REPO:-}}"
run_id="${RUN_ID:-${GH_RUN_ID:-}}"
dry_run=false
[ "${1:-}" = "--dry-run" ] && dry_run=true

warn() { echo "::warning::gh-2893 ci-red reconcile: $1" >&2; }
notice() { echo "::notice::gh-2893 ci-red reconcile: $1"; }
bail() { # best-effort arm: warn, leave everything untouched, stay green
  warn "$1"
  exit 0
}

usage() {
  echo "usage: ci_red_reconcile.sh [--dry-run]  (env: GITHUB_REPOSITORY/GH_REPO, GH_TOKEN, RUN_ID)" >&2
  exit 64
}

[ -n "$repo" ] || bail 'no GITHUB_REPOSITORY/GH_REPO set'
[ -n "$run_id" ] || bail 'no RUN_ID set'

# ── ── this run's proven-green scopes ───────────────────────────────────────
if ! run_json="$(gh api "repos/$repo/actions/runs/$run_id" 2>&1)"; then
  bail "run metadata fetch failed: $run_json"
fi
run_started_at="$(printf '%s' "$run_json" | jq -r '.run_started_at // empty')"
run_url="$(printf '%s' "$run_json" | jq -r '.html_url // empty')"
[ -n "$run_started_at" ] ||
  bail "run $run_id has no run_started_at — refusing to compare recency"
[ -n "$run_url" ] || run_url="https://github.com/$repo/actions/runs/$run_id"

if ! rows_json="$(gh api "repos/$repo/actions/runs/$run_id/jobs?per_page=100" \
  2>&1 | jq -c '[.jobs[] | {n: .name, l: ((.labels // []) | join(",")), c: .conclusion}]' 2>/dev/null)"; then
  bail "run job listing failed: $rows_json"
fi
green_scopes="$(bash "$scopes_sh" green-scopes "$rows_json")"
notice "green scopes proven by run $run_id (success-executed only): $green_scopes"
[ "$green_scopes" != '[]' ] || {
  notice 'nothing proven green by this run — nothing to reconcile'
  exit 0
}

# ── ── open ci-red issues ───────────────────────────────────────────────────
if ! issues_json="$(gh issue list --repo "$repo" --state open --label ci-red \
  --limit 200 --json number,body,author,createdAt,labels 2>&1)"; then
  bail "open ci-red issue listing failed: $issues_json"
fi
if ! printf '%s' "$issues_json" | jq -e 'type == "array"' >/dev/null 2>&1; then
  bail "issue listing returned non-array payload: $issues_json"
fi

green_csv="$(printf '%s' "$green_scopes" | jq -r '.[]' | paste -sd, -)"

count="$(printf '%s' "$issues_json" | jq 'length')"
i=0
while [ "$i" -lt "$count" ]; do
  n="$(printf '%s' "$issues_json" | jq -r ".[$i].number")"
  body="$(printf '%s' "$issues_json" | jq -r --argjson i "$i" '.[$i].body // ""')"
  created_at="$(printf '%s' "$issues_json" | jq -r ".[$i].createdAt // \"\"")"
  author_login="$(printf '%s' "$issues_json" |
    jq -r ".[$i].author.login // \"\"")"
  labels_csv="$(printf '%s' "$issues_json" |
    jq -r "[.[$i].labels[]? | (.name // \"\")] | join(\",\")")"
  i=$((i + 1))

  # human-held circuit breakers are never auto-closed (E2)
  case ",$labels_csv," in
    *,pinned,* | *,needs-human,*)
      notice "#$n is human-held ($labels_csv) — skipped"
      continue
      ;;
  esac

  # authoritative author metadata (association) for the issue body
  if ! issue_json="$(gh api "repos/$repo/issues/$n" 2>&1)"; then
    warn "issue #$n metadata fetch failed — skipped: $issue_json"
    continue
  fi
  issue_login="$(printf '%s' "$issue_json" | jq -r '.user.login // ""')"
  issue_assoc="$(printf '%s' "$issue_json" |
    jq -r '.author_association // ""')"

  # chronological trusted marker entries: body first (at = issue created),
  # then comments in API ascending order. Untrusted sources are skipped by
  # the fold (AC5).
  entries='[]'
  if bash "$scopes_sh" is-trusted-author "$issue_login" "$issue_assoc"; then
    while IFS= read -r payload; do
      [ -n "$payload" ] || continue
      entries="$(printf '%s' "$entries" | jq -cn --argjson e "$entries" \
        --arg p "$payload" --arg at "$created_at" \
        '$e + [{p: $p, at: $at, trusted: true}]')"
    done <<EOF_BODY
$(printf '%s' "$body" |
  sed -n 's/.*<!-- fa-ci-red-scopes \(.*\) -->.*/\1/p')
EOF_BODY
  fi
  if ! comment_rows="$(gh api --paginate "repos/$repo/issues/$n/comments" \
    2>&1 | jq -c '.[] | {p: (.body // ""), at: (.created_at // ""), login: (.user.login // ""), assoc: (.author_association // "")}' 2>/dev/null)"; then
    warn "comment listing for #$n failed — skipped: $comment_rows"
    continue
  fi
  while IFS= read -r comment_row; do
    [ -n "$comment_row" ] || continue
    c_login="$(printf '%s' "$comment_row" | jq -r '.login // ""')"
    c_assoc="$(printf '%s' "$comment_row" | jq -r '.assoc // ""')"
    c_at="$(printf '%s' "$comment_row" | jq -r '.at // ""')"
    bash "$scopes_sh" is-trusted-author "$c_login" "$c_assoc" || continue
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
  has_replace="$(printf '%s' "$active" | jq -r '.has_replace // false')"
  last_marker_at="$(printf '%s' "$active" | jq -r '.last_at // ""')"
  open_scopes="$(printf '%s' "$active" | jq -r '.scopes[]?' 2>/dev/null)"

  # legacy body fallback: bot-authored issues only (a human-opened
  # `[ci-red]` override has no ci-red-report marker and is never
  # auto-closed — ticket §Excluded), and never after a replace marker.
  if [ "$has_replace" != "true" ] &&
    [ "$issue_login" = 'github-actions[bot]' ]; then
    jobs_line="$(printf '%s' "$body" |
      sed -n 's/^\*\*Failed\/cancelled jobs:\*\* //p' | head -1)"
    if [ -n "$jobs_line" ]; then
      names="$(printf '%s' "$jobs_line" |
        sed 's/ \[failure\]//g; s/ \[cancelled\]//g; s/, /\n/g; s/^ *//; s/ *$//')"
      legacy="$(printf '%s\n' "$names" |
        bash "$scopes_sh" names-to-scopes 2>/dev/null || printf '[]')"
      [ "$legacy" != "[]" ] &&
        open_scopes="$open_scopes$(printf '%s' "$legacy" |
          jq -r '.[]' 2>/dev/null)"$'\n'
    fi
  fi
  open_scopes="$(printf '%s' "$open_scopes" | grep -v '^$' | sort -u)"
  [ -n "$open_scopes" ] || continue # nothing blocking on this issue
  [ -n "$last_marker_at" ] || last_marker_at="$created_at"

  # strict recency (E1): this run must have STARTED after the newest
  # trusted red marker; ISO-8601 Z timestamps compare lexicographically
  cleared='' remaining=''
  if [ "$run_started_at" \> "$last_marker_at" ]; then
    while IFS= read -r s; do
      [ -n "$s" ] || continue
      case "$(printf '%s' "$green_scopes" | jq -r --arg s "$s" '. | index($s) != null')" in
        true) cleared="$cleared$s"$'\n' ;;
        *) remaining="$remaining$s"$'\n' ;;
      esac
    done <<EOF_OPEN
$open_scopes
EOF_OPEN
  else
    remaining="$open_scopes"$'\n'
    notice "#$n: run started $run_started_at ≤ last red marker $last_marker_at — not proven newer (E1), no clear"
  fi
  cleared="$(printf '%s' "$cleared" | grep -v '^$' | sort -u)"
  remaining="$(printf '%s' "$remaining" | grep -v '^$' | sort -u)"
  [ -n "$cleared" ] || continue # nothing this run proves newer-green

  cleared_csv="$(printf '%s' "$cleared" | paste -sd, -)"
  if [ -z "$remaining" ]; then
    receipt="✅ Scope(s) [$cleared_csv] verified green in $run_url; auto-closing #$n (gh-2893 ci-green-reconcile: executed success, started $run_started_at after the last red marker)."
    if [ "$dry_run" = 'true' ]; then
      echo "[dry-run] would comment + close #$n: $receipt"
    else
      tmp="$(mktemp)"
      printf '%s' "$receipt" >"$tmp"
      if gh issue comment "$n" --repo "$repo" --body-file "$tmp" >/dev/null 2>&1 &&
        gh issue close "$n" --repo "$repo" --reason completed >/dev/null 2>&1; then
        notice "#$n auto-closed: scopes [$cleared_csv] proven green by $run_url"
      else
        warn "comment/close for #$n failed — issue left open (best-effort)"
      fi
      rm -f "$tmp"
    fi
  else
    remaining_csv="$(printf '%s' "$remaining" | paste -sd, -)"
    remaining_json="$(printf '%s' "$remaining" | jq -Rcn '[inputs | select(length>0)]')"
    marker="$(bash "$scopes_sh" marker "$remaining_json" "$run_id" '[]' replace)" ||
      marker=''
    narrowed="🟢 Scope(s) [$cleared_csv] verified green in $run_url — narrowing the blocked scopes to [$remaining_csv] (gh-2893 ci-green-reconcile; mode:\"replace\" snapshot, run $run_id)."
    if [ -n "$marker" ]; then
      narrowed="$narrowed
$marker"
    fi
    if [ "$dry_run" = 'true' ]; then
      echo "[dry-run] would narrow #$n → [$remaining_csv]: $narrowed"
    else
      tmp="$(mktemp)"
      printf '%s' "$narrowed" >"$tmp"
      if gh issue comment "$n" --repo "$repo" --body-file "$tmp" >/dev/null 2>&1; then
        notice "#$n narrowed to [$remaining_csv] (scopes [$cleared_csv] proven green by $run_url)"
      else
        warn "narrowing comment for #$n failed — marker state unchanged (best-effort)"
      fi
      rm -f "$tmp"
    fi
  fi
done

exit 0
