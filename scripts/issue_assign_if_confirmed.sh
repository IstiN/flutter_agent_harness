#!/usr/bin/env bash
# gh-3223 filing contract — the confirmation gate.
#
# Auto-filers (daily_publish_report.sh, sweep_stale_drafts.sh, ci.yml
# ci-red-report, coverage-gardener.yml, nightly.yml) create their issues
# UNASSIGNED with a `needs-triage` label. This script is the ONLY path that
# hands one to the factory (ai-teammate):
#
#   issue_assign_if_confirmed.sh <issue-number> [options]
#     --reason create|confirm|triage-label   (default: create)
#     --signature S                          normalized error signature / signal
#     --cancelled                            the filing run had NO verdict
#     --repo OWNER/REPO                      (default $GITHUB_REPOSITORY)
#
# Rules (checked in order):
#   1. --cancelled → never assign: a cancelled/no-verdict run files nothing
#      actionable, and any issue it touches stays for human triage;
#   2. already assigned to the assignee → no-op (idempotent — a third red
#      run adds nothing);
#   3. --reason triage-label → assign iff the issue carries the owner label
#      `triage:confirmed`;
#   4. --reason create    → assign iff --signature is non-empty. The CALLER
#      vouches for the rest of the contract (deterministic single-run
#      signal, matches no open issue, run not cancelled);
#   5. --reason confirm   → assign iff --signature is non-empty. The CALLER
#      vouches that the same normalized signature was recorded on this
#      issue by a DIFFERENT run (the second-red-run confirmation).
#
# The assignee login comes from $ASSIGN_IF_CONFIRMED_ASSIGNEE, falling back
# to $DAILY_PUBLISH_ASSIGNEE, falling back to `ai-teammate`.
#
# Best-effort by design: any gh failure warns on stderr and exits 0 — the
# filer's own verdict must never redden because the gate hiccupped.
set -uo pipefail

usage() {
  echo "usage: $0 <issue-number> [--reason create|confirm|triage-label] [--signature S] [--cancelled] [--repo OWNER/REPO]" >&2
}

num=""
reason="create"
sig=""
cancelled=0
repo="${GITHUB_REPOSITORY:-}"

while [ $# -gt 0 ]; do
  case "$1" in
    # a value-taking flag as the LAST arg makes 'shift 2' a silent no-op
    # → infinite parse loop; warn and exit (best-effort must never hang).
    --reason) [ $# -ge 2 ] || { warn "missing value for --reason"; exit 0; }
      reason="$2"; shift 2 ;;
    --signature) [ $# -ge 2 ] || { warn "missing value for --signature"; exit 0; }
      sig="$2"; shift 2 ;;
    --cancelled) cancelled=1; shift ;;
    --repo) [ $# -ge 2 ] || { warn "missing value for --repo"; exit 0; }
      repo="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) num="$1"; shift ;;
  esac
done

assignee="${ASSIGN_IF_CONFIRMED_ASSIGNEE:-${DAILY_PUBLISH_ASSIGNEE:-ai-teammate}}"

warn() { echo "issue_assign_if_confirmed: $*" >&2; }

if [ -z "$num" ]; then
  usage
  exit 0 # best-effort: a missing number must never redden the caller
fi
if [ -z "$repo" ]; then
  warn "no repository (set GITHUB_REPOSITORY or pass --repo) — skipping"
  exit 0
fi

# Rule 1 — cancelled/no-verdict runs never produce an assignee.
if [ "$cancelled" = "1" ]; then
  echo "gate: cancelled/no-verdict filing — #$num stays unassigned (needs-triage)"
  exit 0
fi

case "$reason" in
  create|confirm|triage-label) ;;
  *) warn "unknown reason '$reason' — skipping"; exit 0 ;;
esac

state=$(gh issue view "$num" --repo "$repo" --json assignees,labels 2>/dev/null || true)
if [ -z "$state" ]; then
  warn "could not read issue #$num (permissions? wrong repo?) — skipping"
  exit 0
fi

# Rule 2 — idempotent: already ours, nothing to do.
if jq -e --arg a "$assignee" 'any(.assignees[]?; .login == $a)' >/dev/null 2>&1 \
     <<< "$state"; then
  echo "gate: #$num already assigned to @$assignee — no-op"
  exit 0
fi

# Rules 3-5.
case "$reason" in
  triage-label)
    if ! jq -e 'any(.labels[]?; .name == "triage:confirmed")' >/dev/null 2>&1 \
         <<< "$state"; then
      echo "gate: #$num lacks the triage:confirmed owner label — stays unassigned"
      exit 0
    fi
    ;;
  create|confirm)
    if [ -z "$sig" ]; then
      echo "gate: no signature (no verdict) — #$num stays unassigned (needs-triage)"
      exit 0
    fi
    ;;
esac

if gh issue edit "$num" --repo "$repo" --add-assignee "$assignee" >/dev/null 2>&1; then
  echo "gate: assigned #$num to @$assignee (reason: $reason)"
else
  warn "could not assign #$num to @$assignee (login not assignable?) — stays unassigned (needs-triage)"
fi
exit 0
