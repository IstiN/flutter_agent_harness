#!/usr/bin/env bash
# Daily auto-publish report (issue #161): renders the per-run job-summary
# table and drives the self-healing issue lifecycle.
#
#   whole-run cancellation (every wired leg cancelled AND the plan did not
#     fail) -> files NOTHING: ⏹ rows, ::notice, exit 0 — the run conclusion
#     is already cancelled and the next daily re-runs the legs (gh-3223)
#   failing/cancelled leg -> dedup-guarded filing; when ≥2 entries (legs
#     and/or plan) fail in one run they consolidate into ONE issue
#     "[daily-publish] run <id>: N legs failed" (gh-3223) instead of
#     fanning out per leg
#   EVERY filing is created UNASSIGNED with needs-triage: the factory
#     (ai-teammate) is added only through scripts/issue_assign_if_confirmed.sh —
#     a second red run with the same normalized signature, or an owner's
#     `triage:confirmed` label (gh-3223; incident 53260765343)
#   green leg -> auto-close that leg's still-open issue with a comment
#
# Inputs come from environment (set by the daily-publish.yml report job):

#   PLAN_RESULT         needs.plan.result — a plan failure files its own issue
#   LEG_<NAME>          needs result: success | failure | skipped | cancelled
#   LEG_<NAME>_URL      child run URL (empty on internal/skip paths)
#   LEG_PUBDEV_*        status (up-to-date/private/recovered/release-in-flight/
#                       publish-gate-held),
#                       versions, tag-run URL
#   NEXT_TAG            estimated next tag (informational; legs derive latest+1 themselves)
#   GITHUB_RUN_ID, GITHUB_REPOSITORY, GITHUB_SERVER_URL   runner defaults
#
# Exits non-zero when any leg failed or was cancelled (the daily run goes
# red too); all-skipped stays green (#159 lesson).
set -euo pipefail

repo="${GITHUB_REPOSITORY}"
daily_url="${GITHUB_SERVER_URL}/${repo}/actions/runs/${GITHUB_RUN_ID}"
next_tag="${NEXT_TAG:-}"
failed_legs=""
actions=""
rows="$(mktemp)"
trap 'rm -f "$rows"' EXIT
# gh-3223: the confirmation gate — the ONLY path that hands a filed issue
# to the factory (best-effort; never reddens this report).
gate_script="$(dirname "${BASH_SOURCE[0]}")/issue_assign_if_confirmed.sh"

gh label create daily-publish --repo "$repo" --color B60205 \
  --description "Auto-filed by the daily auto-publish pipeline" >/dev/null 2>&1 || true
gh label create needs-triage --repo "$repo" --color FBCA04 \
  --description "Auto-filed, unconfirmed — factory assignment waits for the gh-3223 confirmation gate" >/dev/null 2>&1 || true

# ── log collection ─────────────────────────────────────────────────────────
# Failing job/step names and the last ~50 log lines, from the child run when
# one exists, else from this daily run's leg job (jobs API — the run is
# still in progress here, and GitHub serves no logs for it mid-run).
failing_steps() { # $1 = child run id ("" = this run), $2 = log prefix
  if [ -n "$1" ]; then
    gh run view "$1" --repo "$repo" --json jobs --jq '
      [.jobs[] | select(.conclusion == "failure" or .conclusion == "cancelled")
        | .name + " — " +
          ([.steps[] | select(.conclusion == "failure" or .conclusion == "cancelled")
            | .name] | join(", "))]
      | join("\n")' 2>/dev/null || true
  else
    # The report job runs INSIDE the daily run, so the run is still in
    # progress here — and GitHub serves no logs for in-progress runs
    # (--log-failed returns empty: issue #208 was filed as "unknown (job
    # cancelled or timed out)" for a leg that died in 4s with a clear
    # error). Job/step data IS served mid-run — read failed steps from it.
    gh run view "$GITHUB_RUN_ID" --repo "$repo" --json jobs 2>/dev/null \
      | jq -r --arg job "$2" '
          [.jobs[] | select(.name == $job
                              and (.conclusion == "failure"
                                or .conclusion == "cancelled"))
            | .name + " — " +
              ([.steps[] | select(.conclusion == "failure"
                               or .conclusion == "cancelled")
                | .name] | join(", "))]
          | join("\n")' 2>/dev/null || true
  fi
}

log_excerpt() { # $1 = child run id ("" = this run), $2 = job-name fragment
  # gh-1478: signal-first excerpt. Grep the failed log for error signal
  # lines and quote the first matches with context; the raw tail is only
  # the fallback when nothing matches (the #1473 tree-noise digest).
  local raw=""
  if [ -n "$1" ]; then
    raw=$(gh run view "$1" --repo "$repo" --log-failed 2>/dev/null \
      | tail -n 400 || true)
  fi
  if [ -z "$raw" ]; then
    # No child log (child in flight/cancelled, or never dispatched). The
    # RUN-level log zip is 409 while the daily run is in progress, but the
    # per-JOB log endpoint serves completed jobs — resolve the failed or
    # cancelled leg job and take ITS log (the #1472 empty-shrug class, and
    # the inject_failure TEST hook shape: a failed leg job, no child run).
    local job_id
    job_id=$(gh run view "$GITHUB_RUN_ID" --repo "$repo" --json jobs \
      2>/dev/null | jq -r --arg frag "$2" '
        [.jobs[] | select((.conclusion == "failure" or .conclusion == "cancelled")
                          and (.name | contains($frag))) | .databaseId]
        | last // empty' 2>/dev/null || true)
    if [ -n "$job_id" ]; then
      raw=$(gh run view --job "$job_id" --repo "$repo" --log 2>/dev/null \
        | tail -n 400 || true)
    fi
  fi
  [ -n "$raw" ] || return 0
  printf '%s\n' "$raw" | signal_excerpt
}

signal_excerpt() { # stdin: log text; stdout: first signal matches w/ context, else tail
  awk '
    { lines[NR] = $0
      if ($0 ~ /::error::|Message from server|(^|[^A-Za-z])error:|(^|[^A-Za-z])FAIL|[Ee]xit code|exited with/) {
        if (++hits <= 3)
          for (i = NR - 3; i <= NR + 3; i++) if (i >= 1) want[i] = 1
      }
    }
    END {
      if (hits == 0) { # no signal line — the raw tail is the fallback
        start = NR - 49; if (start < 1) start = 1
        for (i = start; i <= NR; i++) print lines[i]
        exit
      }
      i = 1; snip = 0
      while (i <= NR) {
        if (!want[i]) { i++; continue }
        if (snip++) print "[...]"
        while (i <= NR && want[i]) { print lines[i]; i++ }
      }
    }'
}

error_signature() { # stdin: excerpt/log; stdout: normalized root-cause signature
  # Priority order: ::error::, Message from server, error:, FAIL, exit-code
  # lines. The signature is the first line of the highest-priority class,
  # stripped of gh log prefixes (job<TAB>step<TAB>timestamp) — the dedup
  # key for the root-cause search (#1473 vs #1452).
  awk '
    {
      pr = 0
      if ($0 ~ /::error::/) pr = 1
      else if ($0 ~ /Message from server/) pr = 2
      else if ($0 ~ /(^|[^A-Za-z])error:/) pr = 3
      else if ($0 ~ /(^|[^A-Za-z])FAIL/) pr = 4
      else if ($0 ~ /[Ee]xit code|exited with/) pr = 5
      if (pr && (best == 0 || pr < best)) { best = pr; sig = $0 }
    }
    END { if (best) print sig }' \
    | awk -F '\t' '{print $NF}' \
    | sed -e 's/^[0-9]\{4\}-[0-9]\{2\}-[0-9]\{2\}T[0-9:.]\{1,\}Z *//' \
        -e 's/^::error:://' \
        -e 's/^Message from server: *//' \
        -e 's/[[:space:]][[:space:]]*/ /g' \
        -e 's/^ //' -e 's/ $//' \
    | cut -c1-200
}

find_issue_by_signature() { # $1 = normalized signature; echoes an open issue number or nothing
  # gh-1478 root-cause dedup: GitHub issue search matches open issues'
  # bodies AND comments — a hit means the root cause is already tracked, so
  # the caller comments there instead of filing a symptom duplicate.
  local q
  q=$(printf '%s' "$1" \
      | tr -cs '[:alnum:]./+-' ' ' \
      | sed -e 's/^ *//' -e 's/ *$//' \
      | cut -c1-200)
  [ -n "$q" ] || return 0
  gh search issues "\"$q\"" --repo "$repo" --state open \
    --match body,comments --limit 5 --json number \
    --jq '.[0].number // empty' 2>/dev/null || true
}

cancelled_job_info() { # $1 = job-name fragment; "name<TAB>startedAt<TAB>completedAt" or nothing
  gh run view "$GITHUB_RUN_ID" --repo "$repo" --json jobs 2>/dev/null \
    | jq -r --arg frag "$1" '
        [.jobs[] | select(.conclusion == "cancelled"
                          and (.name | contains($frag)))]
        | .[0] | if . == null then "" else [.name, .startedAt, .completedAt] | @tsv end' \
    2>/dev/null || true
}

leg_ceiling_minutes() { # $1 = job-name fragment; echoes timeout-minutes from the workflow or nothing
  local wf="${DAILY_PUBLISH_WORKFLOW:-${GITHUB_WORKSPACE:-.}/.github/workflows/daily-publish.yml}"
  [ -f "$wf" ] || return 0
  # The fragment is matched LITERALLY (index, not ~): it contains the CLI
  # leg's `+` ("Leg: CLI + macOS desktop"), which as an unescaped awk ERE
  # operator never matches the workflow yaml — that silently dropped the
  # CLI leg's timeout ceiling from cancelled digests.
  awk -v frag="$1" '
    index($0, "name: ") > 0 && index($0, frag) > 0 { injob = 1; next }
    injob && /^  [A-Za-z0-9_-]+:/ { injob = 0 }
    injob && /^    timeout-minutes:/ {
      line = $0
      sub(/^ *timeout-minutes: */, "", line)
      sub(/[^0-9].*/, "", line)
      if (line != "") print line
      exit
    }' "$wf"
}

fmt_elapsed() { # $1 = seconds -> "359m53s" / "1h2m3s" (unpadded components)
  local s="$1" h m
  h=$((s / 3600)); m=$(((s % 3600) / 60)); s=$((s % 60))
  if [ "$h" -gt 0 ]; then echo "${h}h${m}m${s}s"; else echo "${m}m${s}s"; fi
}

# ISO-UTC → epoch seconds: GNU date (Linux CI) and BSD date (local macOS)
# — the same portable pair release_dedupe_check.sh uses. A bare GNU
# `date -u -d` silently resolved nothing on dev hosts without GNU date and
# degraded the cancelled digest to "killed after unknown elapsed" (gh-1649).
iso_to_epoch() {
  date -u -d "$1" +%s 2>/dev/null && return 0
  date -u -j -f '%Y-%m-%dT%H:%M:%SZ' "$1" +%s 2>/dev/null
}

# ── issue lifecycle ────────────────────────────────────────────────────────
find_open_issue() { # $1 = exact title; echoes the issue number or nothing
  gh issue list --repo "$repo" --state open --label daily-publish \
    --limit 200 --json number,title --jq '.[] | [.number, .title] | @tsv' 2>/dev/null \
    | while IFS=$'\t' read -r n t; do
        if [ "$t" = "$1" ]; then echo "$n"; fi
      done | head -1
}

same_run_issues() { # gh-2359 AC3: open issues already filed from THIS daily run
  # The run URL is the join key: every filer embeds it (**Daily run:** /
  # **Sweep run:**), so same-run different-signature issues (the
  # #2336/#2337 shape — a sweep finding + a leg failure from run
  # 44680178688, one shared root) find each other even though their
  # error signatures never match.
  # gh itself has no --arg flag — the filter runs through real jq, exactly
  # like the sweep's `gh api --paginate … | jq -r --arg …` lookups.
  gh issue list --repo "$repo" --state open --limit 200 --json number,body \
    2>/dev/null \
    | jq -r --arg run_url "$daily_url" \
      '.[] | select((.body // "") | contains($run_url)) | .number' \
    || true
}

entry_digest() { # $1 = leg id, $2 = log prefix, $3 = child run url, $4 = leg result,
                # $5 = output file; echoes the normalized signature ("" = no verdict)
  local leg="$1" prefix="$2" url="$3" result="${4:-failure}" out="$5"
  # Job-name fragment for the own-run jobs API (the yaml display names add
  # parentheticals the report's display names don't carry).
  local frag="${prefix%% (*}"
  local child_id steps excerpt sig
  child_id="${url##*/}"
  steps=$(failing_steps "$child_id" "$prefix")
  excerpt=$(log_excerpt "$child_id" "$frag")
  sig=""
  [ -z "$excerpt" ] || sig=$(printf '%s\n' "$excerpt" | error_signature)

  {
    echo "**Leg:** \`$leg\`"
    # #345/#347: a cancelled leg job means the WATCHER died (whole-run
    # cancellation or leg timeout) — not a child-workflow failure verdict.
    # The child may still be in flight, which is also why the steps/log
    # excerpts below can come up empty mid-run. Say so up front instead of
    # letting "unknown (job cancelled or timed out)" read like a leg defect.
    if [ "$result" = "cancelled" ]; then
      echo "**Leg job result:** cancelled — the leg's watcher was killed mid-watch (whole-run cancellation or leg timeout), NOT a child-workflow failure verdict. The child run may have been healthy or still in flight; correlate its timeline before treating this as a leg defect."
      # gh-1478: a cancelled run gets a real digest — which job was in
      # flight, its timeout-minutes ceiling, elapsed-vs-ceiling — instead of
      # the #1472 empty "no failed-step log available" shrug.
      local cinfo cname cstart cend ceiling
      cinfo=$(cancelled_job_info "$frag")
      ceiling=$(leg_ceiling_minutes "$frag")
      if [ -n "$cinfo" ]; then
        IFS=$'\t' read -r cname cstart cend <<< "$cinfo"
        local celapsed="unknown"
        local cs="" ce=""
        cs=$(iso_to_epoch "$cstart" || true)
        ce=$(iso_to_epoch "$cend" || true)
        if [ -n "$cs" ] && [ -n "$ce" ] && [ "$ce" -ge "$cs" ]; then
          celapsed=$(fmt_elapsed $((ce - cs)))
        fi
        echo "**Cancelled while running:** job \`$cname\` — killed after ${celapsed} elapsed."
        if [ -n "$ceiling" ]; then
          echo "**Timeout ceiling:** \`${ceiling}m\` (timeout-minutes in daily-publish.yml)."
          if [ "$celapsed" != "unknown" ]; then
            local csec_elapsed=$((ce - cs)) csec_ceiling=$((ceiling * 60))
            if [ "$csec_elapsed" -ge $((csec_ceiling - 60)) ]; then
              echo "**Elapsed vs ceiling:** ${celapsed} of ${ceiling}m — at the ceiling, so the leg hit its own timeout (a wedged child or too-tight ceiling; the child chain timeouts are the #351 arithmetic)."
            elif [ "$((csec_elapsed * 2))" -le "$csec_ceiling" ]; then
              echo "**Elapsed vs ceiling:** ${celapsed} of ${ceiling}m — far below the ceiling, so this looks like a whole-run/operator cancellation or an infrastructure kill, not the leg's own timeout."
            else
              echo "**Elapsed vs ceiling:** ${celapsed} of ${ceiling}m — below the ceiling; check the run timeline for a whole-run cancellation before treating this as a leg defect."
            fi
          fi
        fi
      else
        echo "**Cancelled while running:** could not resolve which job was in flight from the jobs API — see the run timeline."
      fi
    fi
    echo "**Daily run:** $daily_url"
    [ -n "$url" ] && echo "**Leg run:** $url"
    echo "**Failing job/step:** ${steps:-unknown (job cancelled or timed out)}"
    if [ -n "$sig" ]; then
      # The normalized signature is both human-visible and machine-matchable
      # (root-cause dedup searches open issues' bodies/comments for it).
      echo "**Error signature:** \`$sig\`"
      echo "<!-- daily-publish-sig: $sig -->"
    fi
    echo
    echo "Failure excerpt (signal-first: error lines with context; raw tail when no signal line matches):"
    echo
    if [ -n "$excerpt" ]; then
      sed -e 's/\t/  /g' -e 's/^/    /' <<< "$excerpt"
    else
      echo "    (no failed-step log available — see the run link)"
    fi
    echo
    echo "---"
    echo "Auto-filed by the daily auto-publish pipeline; auto-closes when this leg goes green. Pause the pipeline with \`gh workflow disable daily-publish.yml -R $repo\`."
  } > "$out"
  printf '%s' "$sig"
}

# ── gh-3223 filing contract ────────────────────────────────────────────────
# Dedup resolves first (signature → per-leg title), then the unresolved
# entries file ONCE: a single entry keeps its per-leg issue; ≥2 consolidate
# into one run-scoped issue. Every create is UNASSIGNED with needs-triage;
# `ai-teammate` is added only through the confirmation gate.

gate_assign() { # $1 = issue number, $2 = reason (create|confirm|triage-label), $3 = signature
  bash "$gate_script" "$1" --repo "$repo" --reason "$2" --signature "$3" \
    >/dev/null 2>&1 || true
}

entries="" # deferred failing entries: id|prefix|url|result ('|': none of the
           # fields ever carries one, and a NON-whitespace IFS keeps the empty
           # url field of plan/cancelled entries intact through `read`)
record_entry() { # <id> <prefix> <url> <result>
  entries+="$1|$2|$3|$4"$'\n'
}

cross_link() { # $1 = created issue url; $2 = peers (newline-separated numbers)
  local created="$1" peers="$2"
  [ -n "$peers" ] || return 0
  local peer_list
  peer_list=$(printf '%s' "$peers" | awk '{printf "%s#%s", (NR > 1 ? ", " : ""), $1}')
  gh issue comment "${created##*/}" --repo "$repo" \
    --body "**Same-run cross-link (gh-2359):** same run as ${peer_list} — roots may be shared. One failing run can file several issues; check whether a single root cause covers them before fixing each in parallel." >/dev/null
  actions+="cross-linked ${created} with same-run issue(s) ${peer_list}"$'\n'
}

file_single() { # one unresolved entry → its per-leg issue (UNASSIGNED + needs-triage)
  local leg="$1" digest="$4"
  local title="[daily-publish] $leg leg failed"
  local peers created
  # Computed BEFORE the create — a same-run peer listed after the create
  # could be this very issue (GitHub list-after-create is only eventually
  # consistent).
  peers=$(same_run_issues)
  printf '\n%s\n' \
    "_Filed UNASSIGNED (gh-3223 filing contract): the factory is assigned only after confirmation — a second red run with the same error signature, or an owner's \`triage:confirmed\` label._" \
    >> "$digest"
  created=$(gh issue create --repo "$repo" --title "$title" --body-file "$digest" \
    --label bug --label daily-publish --label needs-triage 2>/dev/null || true)
  if [ -n "$created" ]; then
    actions+="filed ${created} ($leg failed — unassigned (needs-triage); factory waits for the gh-3223 confirmation gate)"$'\n'
    cross_link "$created" "$peers"
  else
    echo "::warning::could not file the self-healing issue for leg '$leg' (permissions?)"
    actions+="FAILED to file an issue for $leg"$'\n'
  fi
}

file_consolidated() { # $1 = unresolved file (id prefix url result digest), $2 = count
  local unresolved="$1" n="$2"
  local body peers created
  peers=$(same_run_issues)
  body="$(mktemp)"
  {
    echo "**Daily run:** $daily_url"
    echo "**Failing legs:** $n — several entries of this run failed together; ONE consolidated filing instead of a fan-out (gh-3223)."
    echo
    echo "Split into per-leg issues once triage confirms distinct roots. Filed UNASSIGNED — consolidated issues are never auto-assigned: a factory run against an ambiguous multi-root issue is exactly the #3220/#3221/#322 duplicate-PR class."
    echo
    local leg prefix url result digest
    while IFS='|' read -r leg prefix url result digest; do
      [ -n "$leg" ] || continue
      echo "### $leg"
      echo
      cat "$digest"
      echo
    done < "$unresolved"
    echo "---"
    echo "Auto-filed by the daily auto-publish pipeline (consolidated filing, gh-3223). Pause the pipeline with \`gh workflow disable daily-publish.yml -R $repo\`."
  } > "$body"
  created=$(gh issue create --repo "$repo" \
    --title "[daily-publish] run ${GITHUB_RUN_ID}: $n legs failed" \
    --body-file "$body" \
    --label bug --label daily-publish --label needs-triage 2>/dev/null || true)
  if [ -n "$created" ]; then
    actions+="filed ${created} (run ${GITHUB_RUN_ID}: $n legs failed — consolidated, unassigned (needs-triage))"$'\n'
    cross_link "$created" "$peers"
  else
    echo "::warning::could not file the consolidated self-healing issue for run ${GITHUB_RUN_ID} (permissions?)"
    actions+="FAILED to file the consolidated issue for run ${GITHUB_RUN_ID}"$'\n'
  fi
  rm -f "$body"
}

post_process_failures() { # gh-3223: dedup first, then one consolidated filing per run
  local unresolved count digest_tmp=""
  unresolved="$(mktemp)"
  while IFS='|' read -r leg prefix url result; do
    [ -n "$leg" ] || continue
    local digest sigmatch matched_title existing
    digest="$(mktemp)"
    digest_tmp+="$digest "
    sig=$(entry_digest "$leg" "$prefix" "$url" "$result" "$digest")
    # gh-1478 root-cause dedup: when the normalized signature matches an OPEN
    # issue's body/comments (any label — #1452 is not a daily-publish issue),
    # the root cause is already tracked: comment there with the new run link
    # instead of filing a symptom duplicate.
    if [ -n "$sig" ]; then
      sigmatch=$(find_issue_by_signature "$sig")
      if [ -n "$sigmatch" ]; then
        {
          echo "**Root-cause dedup (gh-1478):** this failure's error signature matches #$sigmatch — the digest below is a fresh data point for that issue, not a new bug."
          echo
          cat "$digest"
        } > "$digest.cmt"
        gh issue comment "$sigmatch" --repo "$repo" --body-file "$digest.cmt" >/dev/null
        actions+="updated #${sigmatch} ($leg — signature matches an open root cause)"$'\n'
        rm -f "$digest" "$digest.cmt"
        # gh-3223 confirmation: a DIFFERENT run's digest carrying the same
        # normalized signature is the second-red-run confirmation. A
        # consolidated run-scoped issue is multi-root by definition and is
        # NEVER auto-assigned — triage splits it first.
        matched_title=$(gh issue view "$sigmatch" --repo "$repo" --json title --jq '.title' 2>/dev/null || true)
        # gh-3223 rework: fail-CLOSED - a failed view (empty title) must not
        # confirm-assign a possibly consolidated issue - and a CANCELLED
        # entry has no verdict: it may comment (fresh data point) but must
        # never confirm/assign ai-teammate.
        case "$matched_title" in
          "[daily-publish] run "*) : ;;
          *)
            if [ -n "$matched_title" ] && [ "$result" != "cancelled" ]; then
              gate_assign "$sigmatch" confirm "$sig"
            fi
            ;;
        esac
        continue
      fi
    fi
    existing=$(find_open_issue "[daily-publish] $leg leg failed")
    if [ -n "$existing" ]; then
      gh issue comment "$existing" --repo "$repo" --body-file "$digest" >/dev/null
      actions+="updated #${existing} ($leg still failing)"$'\n'
      rm -f "$digest"
      continue
    fi
    printf '%s|%s|%s|%s|%s\n' "$leg" "$prefix" "$url" "$result" "$digest" \
      >> "$unresolved"
  done <<< "$entries"
  count=$(grep -c . "$unresolved" || true)
  if [ "$count" -eq 1 ]; then
    local leg prefix url result digest
    IFS='|' read -r leg prefix url result digest < "$unresolved"
    file_single "$leg" "$prefix" "$url" "$digest"
  elif [ "$count" -ge 2 ]; then
    file_consolidated "$unresolved" "$count"
  fi
  # digest temp files for every entry this pass (deduped ones already gone)
  # shellcheck disable=SC2086
  [ -z "$digest_tmp" ] || rm -f $digest_tmp
  rm -f "$unresolved"
}

close_if_open() { # $1 = leg id
  local title="[daily-publish] $1 leg failed"
  local existing
  existing=$(find_open_issue "$title")
  if [ -n "$existing" ]; then
    gh issue close "$existing" --repo "$repo" \
      --comment "✅ leg \`$1\` went green again in $daily_url — auto-closing." >/dev/null
    actions+="auto-closed #${existing} ($1 green again)"$'\n'
  fi
}

# ── per-leg processing ─────────────────────────────────────────────────────
# process_leg <id> <display> <result> <url> <version> <links> <status-override>
process_leg() {
  local id="$1" display="$2" result="${3:-}" url="${4:-}" version="${5:-}" links="${6:-}" override="${7:-}"
  local prefix="Leg: $2" icon status
  case "$result" in
    success)
      # A neutral-skip override («skipped: …») marks an UNOBSERVED outcome
      # (#1368 false green: release-in-flight rendered ✅ and auto-closed the
      # leg's stuck-release issue without ever seeing the publish). Render it
      # as a skip — never ✅ — and keep any open leg issue open; only a
      # verified outcome (up-to-date/recovered/private) closes it.
      if [[ "$override" == "skipped:"* ]]; then
        icon="⏭️"
        status="$override"
      else
        icon="✅"
        status="${override:-success}"
        close_if_open "$id"
      fi
      ;;
    failure)
      icon="❌"; status="failure"; failed_legs+="$id "
      record_entry "$id" "$prefix" "$url" "failure"
      ;;
    cancelled)
      icon="⚠️"; status="cancelled (timeout?)"; failed_legs+="$id "
      record_entry "$id" "$prefix" "$url" "cancelled"
      ;;
    *)
      icon="⏭️"; status="skipped"
      ;;
  esac

  local link_cell="-"
  if [ -n "$url" ]; then
    link_cell="[run]($url)"
    [ -n "$links" ] && link_cell+=" • $links"
  elif [ -n "$links" ]; then
    if [ "$result" = "success" ]; then
      link_cell="$links"
    else
      link_cell="$links • [daily run]($daily_url)"
    fi
  fi
  [ -n "$version" ] || version="-"
  echo "| $display | \`$version\` | $icon $status | $link_cell |" >> "$rows"
}

# ── whole-run cancellation gate (gh-3223) ──────────────────────────────────
# Incident 53260765343: a run cancelled ~12 s after dispatch (plan killed
# mid-checkout, every leg `cancelled` with zero steps) fanned out into 7
# issues in a minute. A whole-run kill is the operator/infra's verdict — the
# run conclusion is already cancelled and the next daily re-runs the legs —
# so it files NOTHING: ⏹ rows, ::notice, exit 0. Requires ALL SIX wired
# legs cancelled AND the plan not failed: a single cancelled leg (or a plan
# failure) is still a real verdict and files as usual.
is_whole_run_cancellation() {
  [ "${PLAN_RESULT:-success}" != "failure" ] || return 1
  [ "${LEG_TESTFLIGHT:-}" = "cancelled" ] || return 1
  [ "${LEG_PLAY:-}" = "cancelled" ] || return 1
  [ "${LEG_PUBDEV:-}" = "cancelled" ] || return 1
  [ "${LEG_CLI:-}" = "cancelled" ] || return 1
  [ "${LEG_WEBSITE:-}" = "cancelled" ] || return 1
  [ "${LEG_ADDIN:-}" = "cancelled" ] || return 1
}

if is_whole_run_cancellation; then
  echo "| Plan | - | ⏹ ${PLAN_RESULT:-cancelled} — whole-run cancellation | [daily run]($daily_url) |" >> "$rows"
  while IFS='|' read -r _leg_display; do
    echo "| $_leg_display | - | ⏹ cancelled — whole-run cancellation | [daily run]($daily_url) |" >> "$rows"
  done <<'LEG_ROWS'
TestFlight
Play (Android beta)
pub.dev
CLI + macOS desktop
Website
Outlook add-in
LEG_ROWS
  {
    echo "## Daily auto-publish"
    echo
    echo "Run: $daily_url • est. next tag: \`$next_tag\`"
    echo "| Leg | Version | Status | Links |"
    echo "| --- | --- | --- | --- |"
    cat "$rows"
    echo
    echo "_Whole-run cancellation (gh-3223): every leg was cancelled and the plan did not fail — nothing filed, nothing closed; the next daily re-runs the legs._"
  } >> "${GITHUB_STEP_SUMMARY:-/dev/stdout}"
  echo "::notice::whole-run cancellation (all legs cancelled, plan not failed) — no issues filed, no issues closed"
  exit 0
fi

# Plan job: a failure here means legs never ran correctly — it gets its own
# issue instead of escaping the self-healing loop.
if [ "${PLAN_RESULT:-success}" != "success" ]; then
  record_entry plan "Plan (change detection + versions)" "" "${PLAN_RESULT}"
  failed_legs+="plan "
  echo "| Plan | - | ❌ ${PLAN_RESULT} | [daily run]($daily_url) |" >> "$rows"
else
  close_if_open plan
fi

# pub.dev status override — display names MUST match the workflow job names
# exactly ("Leg: <name>"): the log-prefix filter relies on them.
pubdev_override=""
case "${LEG_PUBDEV_STATUS:-}" in
  private)    pubdev_override="private (publish_to: none)";;
  recovered)  pubdev_override="recovered — tag-publish rerun, pub.dev serves ${LEG_PUBDEV_PUBLISHED:-?}";;
  up-to-date) pubdev_override="up-to-date (pub.dev serves ${LEG_PUBDEV_PUBLISHED:-?})";;
  # gh-1192/#1368: the tag-publish outcome is UNOBSERVED (still executing or
  # the bounded wait lapsed) — neutral, no issue filed, none closed, and the
  # summary renders it as a skip, never a ✅.
  release-in-flight) pubdev_override="skipped: release in flight (tag-publish outcome unobserved this run; the next daily re-verifies)";;
  # gh-3195: the tag run is green but its publish job was SKIPPED by the
  # gh-2872 ci-red fail-closed gate (an open ci-red issue holds the
  # publish path BY DESIGN). Neutral — the blocker ci-red issue is the
  # single tracker, none filed, none closed, rendered as a skip never ✅.
  publish-gate-held) pubdev_override="skipped: publication held by the gh-2872 ci-red gate (open ci-red blocker issue; publish resumes when it closes)";;
esac

process_leg testflight "TestFlight" "${LEG_TESTFLIGHT:-}" "${LEG_TESTFLIGHT_URL:-}" \
  "$next_tag (est.)" "[release](https://github.com/${repo}/releases/tag/${next_tag})"
process_leg play "Play (Android beta)" "${LEG_PLAY:-}" "${LEG_PLAY_URL:-}" \
  "$next_tag (est.)" "[release](https://github.com/${repo}/releases/tag/${next_tag})"
process_leg pubdev "pub.dev" "${LEG_PUBDEV:-}" "${LEG_PUBDEV_URL:-}" \
  "${LEG_PUBDEV_PUBSPEC:-}" "[pub.dev](https://pub.dev/packages/flutter_agent_harness)" "$pubdev_override"
process_leg cli "CLI + macOS desktop" "${LEG_CLI:-}" "${LEG_CLI_URL:-}" \
  "$next_tag (est.)" "[release](https://github.com/${repo}/releases/tag/${next_tag})"
process_leg website "Website" "${LEG_WEBSITE:-}" "${LEG_WEBSITE_URL:-}" \
  "" "[fa1.dev](https://fa1.dev)"
process_leg addin "Outlook add-in" "${LEG_ADDIN:-}" "${LEG_ADDIN_URL:-}" \
  "" "[manifest](https://fa1.dev/outlook/manifest.xml)"

# ── deferred filings: dedup first, then one consolidated issue per run ─────
post_process_failures

# ── job summary ────────────────────────────────────────────────────────────
{
  echo "## Daily auto-publish"
  echo
  echo "Run: $daily_url • est. next tag: \`$next_tag\` (each leg derives latest+1 at its own dispatch)"
  echo "| Leg | Version | Status | Links |"
  echo "| --- | --- | --- | --- |"
  cat "$rows"
  echo
  if [ -n "$actions" ]; then
    echo "### Self-healing issues"
    echo
    printf '%s' "$actions"
  else
    echo "_No issue lifecycle actions this run._"
  fi
} >> "${GITHUB_STEP_SUMMARY:-/dev/stdout}"

if [ -n "$failed_legs" ]; then
  echo "::error::daily-publish legs failed: ${failed_legs% } — issues filed/updated, see the job summary"
  exit 1
fi
echo "daily-publish report complete — no failing legs"
