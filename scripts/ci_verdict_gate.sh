#!/usr/bin/env bash
# Copyright (c) 2026, the Flutter Agent Harness authors.
# Use of this source code is governed by a MIT license that can be found
# in the LICENSE file.
#
# ci_verdict_gate.sh — gh-2830's ONE reader of "is this head publishable".
#
# Usage:
#   ci_verdict_gate.sh <sha> [--channel <name>] [--alarm] [--out <file>]
#
# Prints exactly one verdict on the last stdout line — green | red |
# pending | unknown — and (when --out is given, or GITHUB_OUTPUT is set)
# writes `verdict=<v>` there. ALWAYS exits 0 (usage errors excepted): the
# verdict carries the meaning, callers fail closed on anything but green.
#
# Contexts: the three SM-required contexts (sm-kicker.yml:59, kept in
# sync by test/ci_2830_verdict_gate_test.dart's parity guard):
#   Quality gate | JS engine integration (quickjs-ng) | Binaries smoke gate
#
# Verdict semantics — NOT "newest must be success". Verified live against
# commits/26946bbf/check-runs (2026-12-25): on main and tag heads the
# required contexts are routinely SKIPPED (path-filtered / release-dedupe
# legs register skipped check runs), so a naive gate would pend forever
# and deadlock every channel. Contract (test/ci_2830_verdict_gate_test.dart):
#   * per context, the newest check run (max id) wins — reruns update the
#     same id, new runs of the same workflow mint new ids;
#   * `skipped`/`neutral` inherit the newest NON-skipped conclusion on
#     that sha — a skip never masks an earlier failure (sticky red until
#     a newer non-skipped success; recovery is `gh run rerun --failed`,
#     the repo's own same-sha recovery doctrine, never a retag);
#   * all-skipped (no non-skipped run ever) = satisfied — GitHub
#     required-check parity: branch protection counts skipped as passing;
#   * any queued/in_progress run of a context ⇒ pending — a gate is
#     running NOW (E2: bounded wait / green-neutral skip, never publish);
#   * a context with NO check runs at all ⇒ pending (absent);
#   * failure family (failure/timed_out/canceled/action_required/
#     startup_failure/stale) ⇒ red; all three satisfied ⇒ green;
#   * gh/API error ⇒ unknown — fail-closed like red/pending, and with
#     --alarm a dedup'd `[publish-gate]` issue is filed naming the sha,
#     the channel and the API error (AC10: never silent).
#
# --alarm files the issue only on unknown (red/pending verdicts are
# normal gate states; unknown means the reader itself is broken). Dedup
# key: the 12-char sha in the title — one issue per unreadable sha, ever.
# Requires GH_TOKEN + GITHUB_REPOSITORY; a failed filing prints a
# ::warning:: and never reddens the caller.
set -u

usage() {
  echo "usage: ci_verdict_gate.sh <sha> [--channel <name>] [--alarm] [--out <file>]" >&2
  exit 2
}

sha="${1:-}"; shift 2>/dev/null || true
case "$sha" in '' | -*) usage ;; esac
[ "${sha#-}" = "$sha" ] || usage

channel="${FA_PUBLISH_CHANNEL:-unknown}"
alarm=0
out_file=""
while [ $# -gt 0 ]; do
  case "$1" in
    --channel) channel="$2"; shift 2 ;;
    --alarm) alarm=1; shift ;;
    --out) out_file="$2"; shift 2 ;;
    *) usage ;;
  esac
done
[ -n "$out_file" ] || out_file="${GITHUB_OUTPUT:-}"

# gh-2830: the SM-required contexts, verbatim from sm-kicker.yml:59.
# Parity is guarded by test/ci_2830_verdict_gate_test.dart (parse both).
required_contexts="${FA_PUBLISH_REQUIRED_CONTEXTS:-Quality gate|JS engine integration (quickjs-ng)|Binaries smoke gate}"

repo="${GITHUB_REPOSITORY:-${GH_REPO:-}}"

fail_closed() { # $1 = why (for the log); prints unknown + files the alarm
  echo "::warning::ci_verdict_gate: $1 — FAIL CLOSED (gh-2830: unknown never publishes)" >&2
  emit unknown
  return 0
}

emit() { # $1 = verdict
  echo "$1"
  if [ -n "$out_file" ]; then
    printf 'verdict=%s\n' "$1" >> "$out_file"
    printf 'channel=%s\n' "$channel" >> "$out_file"
  fi
}

# The dedup'd [publish-gate] issue (AC10): one per unreadable sha, ever.
file_alarm() {
  [ "$alarm" -eq 1 ] || return 0
  [ -n "$repo" ] && [ -n "${GH_TOKEN:-${GITHUB_TOKEN:-}}" ] || {
    echo "::warning::ci_verdict_gate: --alarm without GH_TOKEN/GITHUB_REPOSITORY — issue not filed" >&2
    return 0
  }
  short="$(printf '%s' "$sha" | cut -c1-12)"
  title="[publish-gate] CI verdict unreadable for $short ($channel)"
  if gh issue list --repo "$repo" --state open --label publish-gate --limit 100 \
      --json number,title --jq '.[].title' 2>/dev/null | grep -qF "CI verdict unreadable for $short"; then
    echo "::notice::[publish-gate] issue for $short already open — dedup, not re-filed (AC10)"
    return 0
  fi
  gh label create publish-gate --repo "$repo" --color D4C5F9 2>/dev/null
  body=$(printf '%s\n' \
    "The publish gate could not read a CI verdict for head \`$sha\` (channel: \`$channel\`)." \
    "" \
    "- sha: $sha" \
    "- channel: $channel" \
    "- required contexts: $required_contexts" \
    "- API error: $1" \
    "" \
    "Publication stays FAIL-CLOSED for this sha. Recovery: \`gh run rerun --failed\` on the failed gate run, or wait for the next tick to re-read (gh-2830 AC10). This issue is deduped on the sha — never re-filed for the same head.")
  if ! gh issue create --repo "$repo" --label publish-gate \
      --title "$title" --body "$body" 2>/dev/null; then
    echo "::warning::ci_verdict_gate: filing the [publish-gate] issue failed — the verdict stays unknown/fail-closed" >&2
  fi
  return 0
}

[ -n "$repo" ] || { fail_closed "no GITHUB_REPOSITORY/GH_REPO set"; exit 0; }

# One paginated read; newest-per-name analysis below. @tsv keeps the
# parse simple: id <tab> name <tab> status <tab> conclusion(-).
if ! runs="$(gh api "repos/$repo/commits/$sha/check-runs" --paginate \
    --jq '.check_runs[] | [.id, .name, .status, (.conclusion // "-")] | @tsv' 2>&1)"; then
  file_alarm "$runs"
  fail_closed "check-runs read failed for $sha: $runs"
  exit 0
fi

verdict=green
has_red=0
has_pending=0
first_failure=""
first_pending=""
[ -n "$runs" ] || runs=""

IFS='
'
set -f
for ctx in $(printf '%s' "$required_contexts" | tr '|' '\n'); do
  [ -n "$ctx" ] || continue
  # Runs of THIS context, newest id first.
  ctx_runs="$(printf '%s\n' "$runs" | awk -F '\t' -v n="$ctx" '$2 == n { print $1 "\t" $3 "\t" $4 }' | sort -nr)"
  if [ -z "$ctx_runs" ]; then
    first_pending="${first_pending:-$ctx (no check runs)}"
    has_pending=1
    continue
  fi
  # Any live run of the context ⇒ a gate is in flight right now (E2).
  if printf '%s\n' "$ctx_runs" | awk -F '\t' '$2 == "queued" || $2 == "in_progress" { found=1 } END { exit !found }'; then
    first_pending="${first_pending:-$ctx (queued/in_progress)}"
    has_pending=1
    continue
  fi
  # Newest non-skipped conclusion; a skip never masks a failure, and
  # all-skipped = satisfied (GitHub required-check parity).
  state="skipped"
  while IFS="$(printf '\t')" read -r id st concl; do
    [ -n "$id" ] || continue
    case "$concl" in
      skipped | neutral) continue ;;
      success) state="success"; break ;;
      *) state="failed"; first_failure="${first_failure:-$ctx ($concl)}"; break ;;
    esac
  done <<EOF
$ctx_runs
EOF
  case "$state" in
    success) : ;;
    failed) has_red=1 ;;
    skipped) : ;; # satisfied by skip (parity) — contributes nothing bad
  esac
done
set +f

# RED dominates PENDING dominates GREEN: a red context on the sha is a
# verdict, absent/in-flight contexts are merely unresolved.
if [ "$has_red" -eq 1 ]; then
  verdict=red
elif [ "$has_pending" -eq 1 ]; then
  verdict=pending
else
  verdict=green
fi

if [ "$verdict" = "green" ]; then
  echo "ci_verdict_gate: $sha is GREEN — all required contexts satisfied"
elif [ "$verdict" = "red" ]; then
  echo "::notice::ci_verdict_gate: $sha is RED — publication stays stopped (first: ${first_failure:-?})"
elif [ "$verdict" = "pending" ]; then
  echo "::notice::ci_verdict_gate: $sha is PENDING — publication stays stopped (${first_pending:-a required context is not resolved yet})"
fi

emit "$verdict"
exit 0
