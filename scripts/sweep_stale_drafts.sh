#!/usr/bin/env bash
# Daily release-draft sweeper (issue #282), rides daily-publish.yml:
#
#   - lists DRAFT releases older than $SWEEP_MAX_AGE_SECONDS (default 24h);
#   - deletes stale drafts created by the pipeline (author.type == Bot, a
#     *[bot] login, the repo's machine account (DAILY_PUBLISH_ASSIGNEE,
#     default ai-teammate — gh-2287: its drafts (ai-gh-*/ai-pr-*) are
#     User-typed and marker-less but machine-created), OR the body
#     carries a well-formed `release-draft-owner: run/<id>/job/<job>`
#     marker — the exact shape
#     release_lazy_draft.sh / release_attach_or_create.sh stamp and
#     release_draft_guard.sh parses; since the drafts are created with
#     GH_TOKEN=RELEASE_PAT the API author is the PAT's human owner, so
#     the marker is the only ownership proof, gh-2008. Prose that merely
#     MENTIONS the substring or a malformed marker is NOT ownership —
#     those drafts stay human/kept, E1) — draft assets are unpublished by
#     definition and published releases are the artifact store, so
#     deletion is safe (issue #282 E2). The git tag is never touched;
#   - stale HUMAN drafts are listed in the summary, never deleted (E1);
#   - fresh drafts (<24h) are counted, never touched — an in-flight run
#     may legitimately own them. EXCEPTION (gh-2318): a fresh draft with a
#     well-formed release-draft-owner marker is RECLAIMED immediately when
#     its owner run completed, no ci.yml push train on the tag is still
#     queued/in-flight, and the tag's newest concluded ci.yml push train
#     failed with release-provenance SKIPPED (the publish point is
#     unreachable — rerun --failed cannot resurrect skipped jobs, so
#     nobody will ever publish it; the same criterion as ci.yml's gh-2230
#     train-draft-guard, which only sees drafts visible at train end).
#     A rerunnable (FAILED) provenance keeps the draft as the rerun
#     --failed recovery vessel (gh-1899) until it goes stale below;
#   - files ONE deduplicated, self-closing issue (label release-hygiene)
#     whenever anything stale was found — a comment on the open issue
#     instead of a duplicate, auto-closed again once a sweep comes up
#     clean (same convention as nightly.yml / daily_publish_report.sh).
#
# ── orphaned twin drafts are lifecycle-managed hygiene (gh-2372) ───────────
# A MARKED pipeline draft whose tag ALREADY carries a PUBLISHED release is
# a proven orphan twin of the same-run sibling view→create race (v1.0.760:
# the build-extension draft won + was published, the build-macos-cli twin
# rotted 43h and was swept with the misleading "a `gh release create` step
# died" prose; v1.0.763's twin rotted while counted "fresh"). No run can
# ever publish or attach into such a draft — uploads resolve the published
# object by tag — and release_draft_twin_dedupe.sh now self-deletes the
# loser at create time, so any twin the sweep still sees is a best-effort
# leftover. The sweep reclaims these drafts IMMEDIATELY (fresh or stale)
# as routine hygiene (gh-236 convention: visible in the summary, never a
# stale-draft finding — a residual twin must not re-file the recurring
# issue), and the clean-sweep auto-close names the reclaims. Ownership
# proof stays required: an UNMARKED author-bot draft on a published tag
# keeps the bot-bucket finding (no marker → no ownership → existing
# behavior).
#
# ── never-recovered failed-train recovery vessels have a lifecycle (gh-250) ─
# A MARKED pipeline draft whose tag's newest concluded ci.yml push train
# FAILED at release-provenance (rerunnable — the gh-2230 train-draft-guard
# and the gh-2318 fresh reclaim both deliberately KEEP it as the
# `rerun --failed` recovery vessel, gh-1899) is lifecycle-managed once
# stale: a superseded failed train is never rerun (verify_pubdev_release.sh
# heals the LATEST tag only), so the 24h sweep IS the vessel's designed
# expiry, not a rot event. The sweep reclaims it as routine hygiene
# (gh-236/gh-2372 convention: visible in the summary, never a stale-draft
# finding — a designed expiry must not re-file the recurring sweep issue,
# gh-250) and names the owning train (gh-2105 diagnosis) on the entry.
# Fail-safe mirrors the train guard: a queued/in-flight train on the tag
# KEEPS the stale draft (a rerun --failed may be actively using the vessel
# — the next sweep re-examines it); an in-flight owner run keeps the
# FINDING (delete + file — unchanged from the old bot bucket, the draft
# may be mid-upload from a hung run); unmarked drafts and ANY lookup
# failure keep the existing bot-bucket finding semantics (never delete
# blind on an incomplete diagnosis, and a stale draft with NO failed
# train to explain it stays a finding).
#
# ── green fail-closed-train staged drafts have a lifecycle too (gh-3174) ───
# A MARKED pipeline draft whose tag's newest concluded ci.yml push train
# SUCCEEDED with release-provenance ("Sign release checksums") SKIPPED is
# the gh-2872 circuit breaker's designed expiry: a blocked whitelisted scope
# keeps the train GREEN (skipped, not failed), the publish point never ran,
# rerun --failed cannot resurrect skipped jobs, and a post-fix train
# publishes a NEW tag's draft — nobody will ever publish this one. The old
# behavior was the gh-250 bug in a green disguise: train_diagnosis() only
# selects FAILED trains, so this class fell through to the generic "a
# `gh release create` step died" finding (provably false prose — the
# creating run is green) and re-filed the recurring sweep issue (v1.0.933,
# v1.0.938). The sweep reclaims these drafts at the stale expiry as routine
# hygiene (gh-236/2372/250 convention: visible in the summary, never a
# stale-draft finding) and names the green train. Fail-safe mirrors gh-250:
# a queued/in-flight train on the tag, a SUCCESS publish point (the publish
# point ran and a staged draft still rotted — anomaly needing eyes), any
# other publish-point conclusion, an in-flight owner run, unmarked drafts,
# and ANY lookup failure keep the existing bot-bucket finding semantics
# (never reclassify blind on an incomplete diagnosis).
#
# ── artefact-cache drafts have their own lifecycle (gh-236) ────────────────
# The machine loop (dmtools-agents factory: timerAutoCommitAndSave.js →
# releaseArtefacts.uploadRawFile → github_get_or_create_draft_release, tag
# template `ai-{ticketKey}`) writes every fa leg's session/output snapshots
# as assets of a per-ticket DRAFT release `ai-gh-<n>` / `ai-pr-<n>`, created
# with the ai-teammate token — User-typed, marker-less, no Actions run owns
# it. Those drafts are caches by design (never published, assets
# best-effort), NOT failed release-train drafts — but without a lifecycle
# they rotted 24h, were swept as generic bot-bucket findings, and re-filed
# the recurring sweep issue every day (gh-2287 → gh-2318 → gh-236). The
# guard: a machine-account draft whose tag matches `ai-(gh|pr)-<digits>` is
#   - RECLAIMED NOW, any age, when the ticket entity is `closed` — a closed
#     cycle never resumes (a reopened ticket starts a fresh session; the
#     pack's restore path is non-fatal and recreates the cache on "first
#     run"), so the draft is provably garbage the moment the cycle ends;
#   - swept by the existing 24h backstop when the ticket is still open (a
#     parked leg — the cache is recreated if the leg resumes);
#   - kept untouched while the ticket is open and the draft is fresh (an
#     in-flight leg may be writing snapshots into it);
#   - KEPT on any ticket-state lookup failure (never delete blind) — only
#     the 24h backstop then applies.
# The class is EXCLUDED from the sweep-issue finding counters: reclaiming a
# lifecycle-managed cache is routine hygiene, not a stale-draft finding, so
# the issue auto-closes when only cache traffic remains. Human-authored
# `ai-*` drafts are NOT lifecycle-managed (E1 holds — they stay listed,
# kept), and machine-authored non-matching drafts (e.g. a machine-authored
# `vX.Y.Z` train draft) stay in the bot bucket and remain findings.
#
# Drafts are deleted by release id via the API: a draft may carry an empty
# tag_name, which makes every tag-based `gh release delete` ambiguous.
#
# Env: GITHUB_REPOSITORY, GH_TOKEN, SWEEP_MAX_AGE_SECONDS (default 86400),
#      SWEEP_LABEL (default release-hygiene).
set -euo pipefail

repo="${GITHUB_REPOSITORY:?GITHUB_REPOSITORY must be set}"
max_age="${SWEEP_MAX_AGE_SECONDS:-86400}"
label="${SWEEP_LABEL:-release-hygiene}"
# The repo's machine-account identity (same env + default as
# daily_publish_report.sh): drafts authored by it are pipeline-created —
# gh-2287: the ai-teammate factory's drafts (ai-gh-*/ai-pr-*) are User-typed
# and marker-less, so author-only Bot detection bucketed them as human and
# they rotted forever while the sweep issue never auto-closed.
assignee="${DAILY_PUBLISH_ASSIGNEE:-ai-teammate}"
title="[daily-publish] stale release drafts swept"
daily_url="${GITHUB_SERVER_URL:-https://github.com}/$repo/actions/runs/${GITHUB_RUN_ID:-manual}"

# ── failed-train diagnosis (gh-2105 + gh-2318) ──────────────────────────────
# The staged draft's publish owner is the TAG TRAIN (ci.yml's push run on
# the tag ref — release-provenance is the sole publish point, gh-1801).
# Diagnose <tag>'s newest CONCLUDED failed ci.yml push train; prints one
# TSV row:
#
#   train_id <TAB> conclusion <TAB> url <TAB> failed_jobs <TAB> prov_conclusion <TAB> in_flight
#
# `failed_jobs` names the train's failure-concluded jobs (the gh-2105 issue
# prose). `prov_conclusion` is the release-provenance job's OWN conclusion —
# "skipped" means the publish point is UNREACHABLE (`rerun --failed` never
# resurrects skipped jobs — the gh-2230 train-guard criterion), "failure"
# means it is rerunnable (the staged draft is the `rerun --failed` recovery
# vessel, gh-1899 — the stale 24h sweep reclaims it if the train is never
# recovered). `in_flight` is "in_flight" when ANY fetched ci.yml push run
# on the tag has a null conclusion (queued or in progress), "none" when all
# have concluded, and "unknown" if that check fails; the fresh-draft reclaim
# keeps unless it is explicitly "none", because a live train may still
# publish even when an older train failed. The publish-point job is matched
# by its ci.yml `name:` —
# "Sign release checksums" (pinned by test/release_stale_draft_reclaim_test.dart,
# gh-2318 group; update both together). Empty output = no failed train /
# lookup failed; every consumer degrades fail-safe (keep), and nothing
# here may gate the stale >24h delete (the diagnosis is never a
# precondition — gh-2105).
train_diagnosis() {
  local tag="$1" train_json failed_train train_id jobs_json in_flight
  train_json=$(gh run list --repo "$repo" --workflow ci.yml \
    --branch "$tag" --event push --limit 5 \
    --json databaseId,conclusion,url 2>/dev/null || echo "[]")
  in_flight=$(printf '%s' "$train_json" | jq -r '
    if any(.[]; .conclusion == null) then "in_flight" else "none" end
  ' 2>/dev/null || echo "unknown")
  failed_train=$(printf '%s' "$train_json" | jq -cr '
    ([.[] | select(.conclusion != "success" and .conclusion != null)][0]
      | if . == null then empty else
          {c: .conclusion, u: (.url // ""), i: .databaseId}
        end)' 2>/dev/null || echo "")
  [ -n "$failed_train" ] || return 0
  train_id=$(printf '%s' "$failed_train" | jq -r '.i // ""' 2>/dev/null || echo "")
  jobs_json=$(gh run view "$train_id" --repo "$repo" --json jobs 2>/dev/null || echo "")
  printf '%s\t%s\t%s\t%s\t%s\t%s' \
    "$train_id" \
    "$(printf '%s' "$failed_train" | jq -r '.c // "unknown"' 2>/dev/null || echo "unknown")" \
    "$(printf '%s' "$failed_train" | jq -r '.u // ""' 2>/dev/null || echo "")" \
    "$(printf '%s' "$jobs_json" | jq -r '[.jobs[] | select(.conclusion == "failure") | .name] | join(", ")' 2>/dev/null || echo "")" \
    "$(printf '%s' "$jobs_json" | jq -r '([.jobs[] | select(.name == "Sign release checksums")][0].conclusion // "")' 2>/dev/null || echo "")" \
    "$in_flight"
}

# ── green fail-closed-train diagnosis (gh-3174) ────────────────────────────
# Companion to train_diagnosis: that probe only returns FAILED trains, so a
# GREEN train whose release-provenance was fail-closed-SKIPPED (the gh-2872
# circuit breaker — the train stays green, skipped not failed, by design) is
# invisible to it, and a staged draft of such a train fell through to the
# generic "a `gh release create` step died" finding — provably false prose
# (nothing died; v1.0.933/v1.0.938 both had green creating runs). Diagnose
# <tag>'s newest CONCLUDED ci.yml push train when it SUCCEEDED with the
# publish point SKIPPED; prints one TSV row:
#
#   train_id <TAB> url
#
# Only reachable when train_diagnosis() is EMPTY (any non-success concluded
# train wins there), so this train is the newest concluded one. Empty output
# = no green train / provenance ran / a train is queued or in flight /
# lookup failed; every consumer degrades fail-safe (the finding stays —
# never reclassify blind). The publish-point job is matched by the same
# ci.yml `name:` literal as train_diagnosis — "Sign release checksums"
# (pinned by test/release_stale_draft_reclaim_test.dart; update together).
green_train_diagnosis() {
  local tag="$1" train_json green_train train_id jobs_json in_flight
  train_json=$(gh run list --repo "$repo" --workflow ci.yml \
    --branch "$tag" --event push --limit 5 \
    --json databaseId,conclusion,url 2>/dev/null || echo "[]")
  in_flight=$(printf '%s' "$train_json" | jq -r '
    if any(.[]; .conclusion == null) then "in_flight" else "none" end
  ' 2>/dev/null || echo "unknown")
  # A live train may still publish the staged draft — never classify under
  # one (the same fail-safe rule as the gh-250 vessel keep).
  [ "$in_flight" = "none" ] || return 0
  green_train=$(printf '%s' "$train_json" | jq -cr '
    ([.[] | select(.conclusion == "success")][0]
      | if . == null then empty else
          {u: (.url // ""), i: .databaseId}
        end)' 2>/dev/null || echo "")
  [ -n "$green_train" ] || return 0
  train_id=$(printf '%s' "$green_train" | jq -r '.i // ""' 2>/dev/null || echo "")
  jobs_json=$(gh run view "$train_id" --repo "$repo" --json jobs 2>/dev/null || echo "")
  # The publish point must be provably SKIPPED (unreachable — rerun --failed
  # never resurrects skipped jobs). A SUCCESS publish point that still left a
  # staged draft is an anomaly needing eyes: return empty, keep the finding.
  [ "$(printf '%s' "$jobs_json" | jq -r '([.jobs[] | select(.name == "Sign release checksums")][0].conclusion // "")' 2>/dev/null || echo "")" = "skipped" ] || return 0
  printf '%s\t%s' \
    "$train_id" \
    "$(printf '%s' "$green_train" | jq -r '.u // ""' 2>/dev/null || echo "")"
}


gh label create "$label" --repo "$repo" --color B60205 \
  --description "Auto-filed by the release-draft sweeper" >/dev/null 2>&1 || true
# gh-3223 filing contract: filings created UNASSIGNED with needs-triage; the
# factory (ai-teammate) is added only through the confirmation gate.
gh label create needs-triage --repo "$repo" --color FBCA04 \
  --description "Auto-filed, unconfirmed — factory assignment waits for the gh-3223 confirmation gate" >/dev/null 2>&1 || true
gate_script="$(dirname "${BASH_SOURCE[0]}")/issue_assign_if_confirmed.sh"

# ── inventory ──────────────────────────────────────────────────────────────
# gh api --paginate emits one JSON array per page; the jq stream filter
# flattens them all. The roster is fetched ONCE and read twice: the draft
# rows below, plus (gh-2372) the set of tags that already carry a PUBLISHED
# release — the twin-orphan criterion. Bucketing happens in jq so the whole
# rule is reviewable in one place:
#   artifacts (machine account + ai-(gh|pr)-<n> tag — gh-236)
#                    -> lifecycle-managed: reclaim at cycle end / 24h
#                    backstop / keep in flight; NEVER a sweep finding
#   stale + pipeline (bot author, the machine account, or well-formed
#                    release-draft-owner: run/<id>/job/<job>
#                    marker in the body) -> delete, name the marker run
#   stale + human (no marker)          -> keep, list
#   fresh                              -> untouched, EXCEPT the gh-2318
#                    reclaim: a marked draft whose owner run completed and
#                    whose tag's train failed with release-provenance
#                    SKIPPED (publish point unreachable) is deleted NOW
roster=$(gh api --paginate "repos/$repo/releases")
# gh-2372: the tags that already carry a PUBLISHED release. Multi-page
# safe: the filter runs per page-array, so the joins are re-joined in bash.
published_tags=$(printf '%s' "$roster" \
  | jq -r '[.[] | select(.draft == false) | (.tag_name // "")] | join(" ")' \
  | tr '\n' ' ')
drafts=$(printf '%s' "$roster" | jq -r --argjson maxage "$max_age" --arg assignee "$assignee" '
  [ .[] | select(.draft == true)
    | { stale: ((now - (.created_at | fromdateiso8601)) > $maxage),
        bucket: (
          # gh-236 first: the machine loop artefact-cache class, keyed on
          # the machine account AND the `ai-{ticketKey}` tag shape the
          # factory releaseArtefacts.buildTag() produces (lowercased,
          # non-alnum to '-', so `GH-2288` becomes `ai-gh-2288`,
          # `pr-2293` becomes `ai-pr-2293`). Human-authored ai-* drafts and
          # machine-authored vX.Y.Z drafts never match and fall through to
          # the buckets below.
          if (((.author.login // "") == $assignee)
              and ((.tag_name // "") | test("^ai-(gh|pr)-[0-9]+$")))
          then "artifacts"
          elif ((now - (.created_at | fromdateiso8601)) > $maxage)
          then (if ((.author.type // "User") == "Bot"
                    or ((.author.login // "") | test("\\[bot\\]$"))
                    or ((.author.login // "") == $assignee)
                    or ((.body // "") | test("release-draft-owner: run/[0-9]+/job/")))
               then "bot" else "human" end)
          else "fresh" end),
        tag: (.tag_name // "(untagged)"),
        id: (.id | tostring),
        created: (.created_at // "?"),
        author: (.author.login // "unknown"),
        # Exact creating run parsed from the ownership marker ("" for
        # non-marker drafts) — the creating run executed on main, so a
        # tag-ref run lookup cannot find it (gh-2008). The capture
        # requires the WELL-FORMED run/<id>/job/<name> shape — the same
        # class the bucket rule above, release_draft_guard.sh and
        # release_draft_twin_dedupe.sh match: a body that merely MENTIONS
        # `release-draft-owner: run/<digits>/` without the /job/ segment
        # is prose, not ownership (E1) — its run stays "" so the twin
        # pre-check and the early-reclaim gates never act on it. The
        # array wrapper keeps exactly one value: a bare capture(...)? on a
        # non-matching body yields an EMPTY stream, and an empty field
        # would drop the whole draft row from the object stream.
        run: ([ (.body // "")
                | capture("release-draft-owner: run/(?<run>[0-9]+)/job/")?
                | .run ]
              | .[0] // "") } ]
  | sort_by(.created)[]
  # Column order matters: `read` collapses runs of whitespace IFS chars, so
  # the only possibly-EMPTY field (.run — marker-less drafts) must stay
  # LAST; .stale sits before it (gh-236: the artifacts branch branches on it).
  | [ .bucket, .tag, .id, .created, .author, .stale, .run ] | @tsv')

deleted=""
deleted_tags=""
deleted_count=0
failed_trains=0
# gh-2318: fresh (<24h) pipeline drafts reclaimed early — provably
# never-publishable (completed owner, failed train with skipped
# release-provenance). Tracked separately from the >24h sweep deletions.
reclaimed=""
reclaimed_tags=""
reclaimed_count=0
humans=""
human_tags=""
fresh_count=0
# gh-236: machine-loop artefact-cache drafts — lifecycle-managed, NOT
# sweep findings (reclaiming a cache whose ticket cycle ended is routine
# hygiene; the issue must auto-close when only cache traffic remains).
#   reclaimed at cycle end (ticket closed, any age) / swept by the 24h
#   backstop (ticket still open / state unknown) / kept (fresh + open).
art_reclaimed=""
art_reclaimed_tags=""
art_reclaimed_count=0
art_swept=""
art_swept_tags=""
art_swept_count=0
art_kept_tags=""
art_kept_count=0
# gh-2372: orphaned twin drafts (marked draft, tag already published) —
# lifecycle-managed hygiene like the artefact caches above: reclaimed at
# ANY age, visible in the summary, never a stale-draft finding.
twins=""
twin_tags=""
twin_count=0
# gh-250: never-recovered failed-train recovery vessels — lifecycle-managed
# hygiene like twins above: reclaimed at the 24h expiry (the deletion point
# is unchanged from the old bot bucket), never a stale-draft finding.
rv_reclaimed=""
rv_reclaimed_tags=""
rv_reclaimed_count=0
rv_kept=""
rv_kept_tags=""
rv_kept_count=0
# gh-3174: green fail-closed-train staged drafts — the gh-2872 circuit
# breaker's designed expiry (the train stayed GREEN with a SKIPPED publish
# point, so train_diagnosis never saw it). Lifecycle-managed hygiene like
# the vessels above: reclaimed at the stale expiry, never a finding.
cb_reclaimed=""
cb_reclaimed_tags=""
cb_reclaimed_count=0

while IFS=$'\t' read -r bucket tag id created author stale marker_run; do
  [ -n "$bucket" ] || continue
  # ── gh-2372 twin pre-check (before the bucket dispatch) ────────────────
  # A MARKED draft whose tag already carries a PUBLISHED release is a
  # proven orphan twin of the sibling create race: nothing can ever
  # publish or attach into it (uploads resolve the published object by
  # tag), and release_draft_twin_dedupe.sh now self-deletes the loser at
  # create time — anything the sweep still sees is a best-effort
  # leftover. Reclaimed at ANY age as routine hygiene, never a finding.
  # The artifacts bucket is excluded (lifecycle-managed above); unmarked
  # drafts have no ownership proof and stay in their buckets (E1).
  twin_published=false
  case " $published_tags " in *" $tag "*) twin_published=true ;; esac
  if [ "$twin_published" = "true" ] && [ -n "$marker_run" ] \
    && [ "$bucket" != "artifacts" ] && [ "$tag" != "(untagged)" ]; then
    gh api -X DELETE "repos/$repo/releases/$id" >/dev/null
    twin_count=$((twin_count + 1))
    twin_tags="$twin_tags $tag"
    run_url="${GITHUB_SERVER_URL:-https://github.com}/$repo/actions/runs/$marker_run"
    twins="$twins- \`$tag\` — created $created by @$author; creating run: $run_url\n  - reclaimed as an orphaned twin draft: the tag already carries a PUBLISHED release, so no run could ever publish or attach into this one (the same-run sibling create race won — gh-2372; self-deduped at create by release_draft_twin_dedupe.sh, this sweep is the backstop). Routine hygiene (gh-236 convention) — not a stale-draft finding.\n"
    continue
  fi
  case "$bucket" in
    artifacts)
      # gh-236: the machine loop's per-ticket artefact-cache draft
      # (`ai-gh-<n>` / `ai-pr-<n>` — timerAutoCommitAndSave.js snapshot
      # storage). The tag shape was validated by the jq bucket rule, so
      # `gh #<num>` / `pr #<num>` parsing below is total. State lookup:
      # the issues REST API serves PRs too (state=closed covers merged).
      # Any lookup failure yields an empty state — fail-safe: no early
      # reclaim, only the 24h backstop below may delete.
      rest="${tag#ai-}"
      kind="${rest%%-*}"
      num="${rest##*-}"
      state=$(gh api "repos/$repo/issues/$num" 2>/dev/null \
        | jq -r '.state // ""' 2>/dev/null || echo "")
      if [ "$state" = "closed" ]; then
        gh api -X DELETE "repos/$repo/releases/$id" >/dev/null
        art_reclaimed_count=$((art_reclaimed_count + 1))
        art_reclaimed="$art_reclaimed- \`$tag\` — created $created by @$author; ticket cycle ended (\`$kind #$num\` closed) — reclaimed at cycle end, no 24h wait: a closed cycle never resumes and the cache is recreated on any future first run (gh-236)\n"
        art_reclaimed_tags="$art_reclaimed_tags $tag"
      elif [ "$stale" = "true" ]; then
        gh api -X DELETE "repos/$repo/releases/$id" >/dev/null
        art_swept_count=$((art_swept_count + 1))
        art_swept="$art_swept- \`$tag\` — created $created by @$author; swept after 24h with the ticket still open or its state unknown (parked leg — the cache is recreated if the leg resumes; gh-236)\n"
        art_swept_tags="$art_swept_tags $tag"
      else
        art_kept_count=$((art_kept_count + 1))
        art_kept_tags="$art_kept_tags $tag"
      fi
      ;;
    fresh)
      # gh-2318: "fresh — untouched" is right while an in-flight run may
      # own the draft, but a fresh draft can already be PROVABLY
      # never-publishable: the v1.0.739 shape — a daily-child staging leg
      # minted the tag (release_tag_mint.sh) and staged the draft, the
      # freshly fired train failed upstream of release-provenance, and the
      # gh-2230 train-draft-guard either ran before the draft existed (a
      # long attach leg created it later) or kept it while its owner was
      # still in-flight. Nothing re-examined such a draft with train
      # knowledge, so it rotted the full 24h and re-filed the recurring
      # sweep issue. Apply the train guard's EXACT criterion here —
      # reclaim only a well-formed-marker draft whose owner run COMPLETED,
      # whose tag has NO queued/in-flight ci.yml push train, and whose
      # newest concluded ci.yml push train failed with release-provenance
      # SKIPPED (rerun --failed cannot resurrect skipped jobs — nobody
      # will ever publish it). Fail-safe keeps mirror the train guard:
      # unmarked/human drafts (E1), an in-flight owner run (possibly
      # mid-upload), ANY queued/in-flight tag train (it may still publish
      # even when an older train failed), a rerunnable FAILED provenance
      # (that draft stays the `rerun --failed` recovery vessel, gh-1899,
      # until the stale sweep), any lookup failure (never delete blind),
      # and untagged drafts (no train to diagnose).
      if [ -n "$marker_run" ] && [ "$tag" != "(untagged)" ]; then
        owner_status=$(gh run view "$marker_run" --repo "$repo" --json status 2>/dev/null \
          | jq -r '.status // empty' 2>/dev/null || echo "")
        if [ "$owner_status" = "completed" ]; then
          diag=$(train_diagnosis "$tag")
          train_url_found=$(printf '%s' "$diag" | cut -f3)
          failed_jobs=$(printf '%s' "$diag" | cut -f4)
          prov_conclusion=$(printf '%s' "$diag" | cut -f5)
          train_conclusion=$(printf '%s' "$diag" | cut -f2)
          train_in_flight=$(printf '%s' "$diag" | cut -f6)
          if [ -n "$diag" ] && [ "$prov_conclusion" = "skipped" ] \
            && [ "$train_in_flight" = "none" ]; then
            gh api -X DELETE "repos/$repo/releases/$id" >/dev/null
            reclaimed_count=$((reclaimed_count + 1))
            failed_trains=$((failed_trains + 1))
            run_url="${GITHUB_SERVER_URL:-https://github.com}/$repo/actions/runs/$marker_run"
            train_line="  - tag train: ${train_url_found:-<url unavailable>} concluded ${train_conclusion:-unknown} — the staged draft was never published (release-provenance, the sole publish point, is gated behind the tag train; a superseded failed train is never rerun — verify_pubdev_release.sh heals the LATEST tag only)"
            [ -n "$failed_jobs" ] && train_line="$train_line; failed jobs: $failed_jobs"
            reclaimed="$reclaimed- \`$tag\` — created $created by @$author; creating run: $run_url\n  - reclaimed early: the draft is younger than $((max_age / 3600))h but its publish point is unreachable (failed train, skipped release-provenance — rerun --failed cannot resurrect skipped jobs), so no in-flight run can own it and nobody will ever publish it (gh-2318)\n$train_line\n"
            reclaimed_tags="$reclaimed_tags $tag"
            continue
          fi
        fi
      fi
      fresh_count=$((fresh_count + 1))
      ;;
    human)
      humans="$humans- \`$tag\` — created $created by @$author (human draft: listed, kept)\n"
      human_tags="$human_tags $tag"
      ;;
    bot)
      # gh-250: a stale MARKED draft whose failed train explains it is the
      # never-recovered `rerun --failed` recovery vessel (gh-1899) —
      # lifecycle-managed hygiene (gh-236/gh-2372 convention), NOT a
      # stale-draft finding: the keep was deliberate (the gh-2230 train
      # guard and the gh-2318 fresh reclaim both defer the vessel to this
      # sweep) and a superseded failed train is never rerun, so the 24h
      # expiry landing here is the designed lifecycle completing, not a
      # rot event. Fail-safe mirrors the train guard (see the header
      # block): a queued/in-flight train on the tag KEEPS the draft (a
      # rerun --failed may be actively using the vessel); an in-flight
      # owner run keeps the FINDING (delete + file — unchanged from the
      # old bot bucket: the draft may be mid-upload from a hung run);
      # unmarked drafts and any lookup failure fall through to the
      # bot-bucket finding below — an incomplete diagnosis must never
      # reclassify, and a stale draft with NO failed train to explain it
      # stays a finding (the create really may have died).
      if [ -n "$marker_run" ] && [ "$tag" != "(untagged)" ]; then
        owner_status=$(gh run view "$marker_run" --repo "$repo" --json status 2>/dev/null \
          | jq -r '.status // empty' 2>/dev/null || echo "")
        if [ "$owner_status" = "completed" ]; then
          diag=$(train_diagnosis "$tag")
          if [ -n "$diag" ]; then
            prov_conclusion=$(printf '%s' "$diag" | cut -f5)
            train_conclusion=$(printf '%s' "$diag" | cut -f2)
            train_url_found=$(printf '%s' "$diag" | cut -f3)
            failed_jobs=$(printf '%s' "$diag" | cut -f4)
            train_in_flight=$(printf '%s' "$diag" | cut -f6)
            if [ "$train_in_flight" != "none" ]; then
              # "in_flight" (a queued/in-flight ci.yml push run on the tag)
              # or "unknown" (the check itself failed) — the live train may
              # still publish the staged draft, and a `rerun --failed` of
              # the failed train re-uses it as the gh-1899 vessel: keep.
              rv_kept_count=$((rv_kept_count + 1))
              rv_kept_tags="$rv_kept_tags $tag"
              rv_kept="$rv_kept- \`$tag\` — created $created by @$author — kept although stale: a queued/in-flight ci.yml push train on the tag may still publish it (a rerun --failed re-uses the staged draft as its gh-1899 recovery vessel); re-examined at the next sweep\n"
              continue
            fi
            # Publish point diagnosable? Only the documented set
            # (docs/ci.md): skipped = unreachable, failure/cancelled =
            # rerunnable-but-never-recovered. An empty conclusion
            # (provenance job absent from the failed train's job list,
            # or the lookup failed) or any OTHER conclusion (e.g.
            # success — the publish point RAN and a staged draft still
            # rotted: anomaly needing eyes) cannot prove the lifecycle —
            # fall through to the finding below (never reclassify on an
            # incomplete diagnosis).
            prov_reason=""
            case "$prov_conclusion" in
              skipped)
                prov_reason="its publish point is unreachable (failed train, skipped release-provenance — rerun --failed cannot resurrect skipped jobs; the gh-2318 criterion, reaching this sweep only because the draft was created after the train-guard ran)"
                ;;
              failure | cancelled)
                prov_reason="its publish point was rerunnable (${prov_conclusion} release-provenance) but the rerun --failed recovery vessel (gh-1899) was never recovered — a superseded failed train is never rerun (verify_pubdev_release.sh heals the LATEST tag only)"
                ;;
              *) ;;
            esac
            if [ -n "$prov_reason" ]; then
              reason="$prov_reason"
              gh api -X DELETE "repos/$repo/releases/$id" >/dev/null
              rv_reclaimed_count=$((rv_reclaimed_count + 1))
              run_url="${GITHUB_SERVER_URL:-https://github.com}/$repo/actions/runs/$marker_run"
              train_line="  - tag train: ${train_url_found:-<url unavailable>} concluded ${train_conclusion:-unknown} — the staged draft was never published (release-provenance, the sole publish point, is gated behind the tag train)"
              [ -n "$failed_jobs" ] && train_line="$train_line; failed jobs: $failed_jobs"
              rv_reclaimed="$rv_reclaimed- \`$tag\` — created $created by @$author; creating run: $run_url\n  - reclaimed at the stale expiry: $reason. If the tag should still ship, re-mint the release (a rerun cannot rebuild the staged draft once reclaimed). Routine hygiene (gh-236 convention) — not a stale-draft finding.\n$train_line\n"
              rv_reclaimed_tags="$rv_reclaimed_tags $tag"
              continue
            fi
          else
            # gh-3174: no FAILED train explains the draft — but a GREEN
            # train whose release-provenance was fail-closed-SKIPPED (the
            # gh-2872 circuit breaker) explains it just as fully: the
            # publish point never ran, rerun --failed cannot resurrect
            # skipped jobs, and a post-fix train publishes a NEW tag's
            # draft — nobody will ever publish this one. Reclaim as
            # routine hygiene (the gh-236/2372/250 convention: visible,
            # never a finding). Fail-safe: an empty probe (no green train,
            # provenance ran, a train in flight, lookup failed) keeps the
            # existing finding below — never reclassify blind.
            cb_diag=$(green_train_diagnosis "$tag")
            if [ -n "$cb_diag" ]; then
              cb_train_url=$(printf '%s' "$cb_diag" | cut -f2)
              gh api -X DELETE "repos/$repo/releases/$id" >/dev/null
              cb_reclaimed_count=$((cb_reclaimed_count + 1))
              run_url="${GITHUB_SERVER_URL:-https://github.com}/$repo/actions/runs/$marker_run"
              cb_reclaimed="$cb_reclaimed- \`$tag\` — created $created by @$author; creating run: $run_url\n  - reclaimed at the stale expiry: the tag train ran GREEN with the publish point fail-closed-SKIPPED (gh-2872 circuit breaker — blocked scopes keep the train green while release-provenance, the sole publish point, never runs; rerun --failed cannot resurrect skipped jobs, and a post-fix train publishes a NEW tag's draft). Nothing died — routine hygiene (gh-236 convention), not a stale-draft finding.\n  - tag train: ${cb_train_url:-<url unavailable>} concluded success — release-provenance skipped (gh-2872 fail-closed)\n"
              cb_reclaimed_tags="$cb_reclaimed_tags $tag"
              continue
            fi
          fi
        fi
      fi
      gh api -X DELETE "repos/$repo/releases/$id" >/dev/null
      deleted_count=$((deleted_count + 1))
      # Name the creating run so a RECURRING stuck draft points at its
      # broken step instead of rotting silently (AC2). Marker drafts name
      # it exactly (the stamping scripts write run/<id>); untagged
      # author-bot drafts fall back to the newest run on the tag ref;
      # dispatch-time drafts have no run on their ref — then say so.
      run_url=""
      if [ -n "$marker_run" ]; then
        run_url="${GITHUB_SERVER_URL:-https://github.com}/$repo/actions/runs/$marker_run"
      elif [ "$tag" != "(untagged)" ]; then
        run_url=$(gh run list --repo "$repo" --branch "$tag" --limit 1 \
          --json url --jq '.[0].url // empty' 2>/dev/null || true)
      fi
      if [ -z "$run_url" ]; then
        if [ "$author" = "$assignee" ]; then
          # gh-2287: a machine-account draft carries no marker (the
          # automation created it with its own token, outside this repo's
          # runners) — name the account as the creator; the dispatch-time
          # "creating step died mid-run" prose below would misdirect the
          # RCA (gh-2105 class) — nothing died.
          run_url="the @$assignee automation loop (machine-account draft — created outside this repo's runners, no Actions run owns it)"
        else
          run_url="no run on ref \`$tag\` (dispatch-time draft — the creating step died mid-run)"
        fi
      fi
      # gh-2105: the staging draft's publish owner is the TAG TRAIN
      # (ci.yml's push run on the tag ref — release-provenance is the
      # sole publish point, gh-1801). When that train failed, the
      # creating run named above is NOT the broken step — the train is,
      # and a superseded failed train is never rerun
      # (verify_pubdev_release.sh heals the LATEST tag only). Name it
      # (URL + conclusion + failed jobs) so the sweep issue points at
      # the true blocker. Any lookup failure degrades to the static
      # prose below — the delete + issue filing must never depend on
      # the diagnosis.
      train_line=""
      if [ "$tag" != "(untagged)" ]; then
        diag=$(train_diagnosis "$tag")
        if [ -n "$diag" ]; then
          train_conclusion=$(printf '%s' "$diag" | cut -f2)
          train_url_found=$(printf '%s' "$diag" | cut -f3)
          failed_jobs=$(printf '%s' "$diag" | cut -f4)
          failed_trains=$((failed_trains + 1))
          train_line="  - tag train: ${train_url_found:-<url unavailable>} concluded ${train_conclusion:-unknown} — the staged draft was never published (release-provenance, the sole publish point, is gated behind the tag train; a superseded failed train is never rerun — verify_pubdev_release.sh heals the LATEST tag only)"
          [ -n "$failed_jobs" ] && train_line="$train_line; failed jobs: $failed_jobs"
          train_line="$train_line\n"
        fi
      fi
      deleted="$deleted- \`$tag\` — created $created by @$author; creating run: $run_url\n$train_line"
      deleted_tags="$deleted_tags $tag"
      ;;
  esac
done <<< "$drafts"

# ── issue lifecycle (dedup + self-closing) ─────────────────────────────────
find_open_issue() { # echoes the issue number of the open sweep issue, or nothing
  gh issue list --repo "$repo" --state open --label "$label" \
    --limit 100 --json number,title --jq '.[] | [.number, .title] | @tsv' 2>/dev/null \
    | while IFS=$'\t' read -r n t; do
        if [ "$t" = "$title" ]; then echo "$n"; fi
      done | head -1
}

same_run_issues() { # gh-2359 AC3: open issues already filed from THIS run
  # The run URL is the join key (the leg-filer embeds the same
  # **Daily run:**/**Sweep run:** URL): a sweep finding and a leg failure
  # from one daily run (the #2336/#2337 shape) share roots even though
  # their error signatures never match.
  # gh itself has no --arg flag — the filter runs through real jq, exactly
  # like this script's `gh api --paginate … | jq -r --arg …` draft lookups.
  gh issue list --repo "$repo" --state open --limit 200 --json number,body \
    2>/dev/null \
    | jq -r --arg run_url "$daily_url" \
      '.[] | select((.body // "") | contains($run_url)) | .number' \
    || true
}

stale_count=$((deleted_count + reclaimed_count + $(printf '%s' "$humans" | grep -c . || true) ))

if [ "$stale_count" -gt 0 ]; then
  body=$(mktemp)
  {
    echo "**Sweep run:** $daily_url"
    echo "**Swept:** $deleted_count stale pipeline-created draft(s) older than $((max_age / 3600))h"
    printf '%b' "$deleted"
    # gh-2318: fresh drafts reclaimed early — their publish point is
    # unreachable, so the 24h wait would only delay the inevitable and
    # keep the sweep issue recurring (see the branch comment for the
    # full fail-safe keep list).
    if [ "$reclaimed_count" -gt 0 ]; then
      echo
      echo "**Reclaimed early (<$((max_age / 3600))h):** $reclaimed_count fresh pipeline draft(s) whose publish point is unreachable (gh-2318)"
      printf '%b' "$reclaimed"
    fi
    [ -n "$humans" ] && { echo; echo "**Kept (human drafts, listed not deleted — E1):**"; printf '%b' "$humans"; }
    # gh-236: cache lifecycle activity rides the filed issue for
    # visibility — in its own section, with the release-failure prose
    # never attached (nothing died, nothing failed to publish). It does
    # NOT contribute to the finding count above.
    if [ "$((art_reclaimed_count + art_swept_count))" -gt 0 ]; then
      echo
      echo "**Artefact-cache drafts (machine-loop \`ai-gh-*\`/\`ai-pr-*\` caches — lifecycle-managed, not release failures):** $art_reclaimed_count reclaimed at cycle end, $art_swept_count swept after 24h"
      printf '%b' "$art_reclaimed"
      printf '%b' "$art_swept"
    fi
    # gh-2372: orphaned twin reclaims ride the filed issue for visibility —
    # own section, hygiene prose, never part of the finding counters.
    if [ "$twin_count" -gt 0 ]; then
      echo
      echo "**Orphaned twin drafts (gh-2372 — lifecycle-managed hygiene, not release failures):** $twin_count reclaimed"
      printf '%b' "$twins"
    fi
    # gh-250: never-recovered recovery-vessel reclaims ride the filed issue
    # for visibility the same way — own section, hygiene prose, never part
    # of the finding counters.
    if [ "$((rv_reclaimed_count + rv_kept_count))" -gt 0 ]; then
      echo
      echo "**Recovery-vessel drafts (never-recovered failed tag trains — lifecycle-managed hygiene, gh-250):** $rv_reclaimed_count reclaimed at the stale expiry, $rv_kept_count kept (train in flight)"
      printf '%b' "$rv_reclaimed"
      printf '%b' "$rv_kept"
    fi
    # gh-3174: green fail-closed-train reclaims ride the filed issue the
    # same way — own section, hygiene prose, never part of the finding
    # counters.
    if [ "$cb_reclaimed_count" -gt 0 ]; then
      echo
      echo "**Fail-closed skipped-train drafts (green train, publish point unreachable — gh-2872 designed expiry, gh-3174):** $cb_reclaimed_count reclaimed"
      printf '%b' "$cb_reclaimed"
    fi
    echo
    echo "**Fresh drafts (<$((max_age / 3600))h):** $fresh_count — untouched (an in-flight run may own them)"
    if [ "$art_kept_count" -gt 0 ]; then
      echo "**Artefact-cache drafts kept (ticket in flight):** $art_kept_count — reclaimed when the cycle closes, swept after 24h if parked (gh-236)"
    fi
    echo
    if [ "$failed_trains" -gt 0 ]; then
      echo "**Failed tag trains named above:** $failed_trains"
      echo
      echo "A stale draft whose tag train failed means the publish owner never ran — the draft was the gh-1801 staging draft and release-provenance (its sole publish point) is gated behind the failed train. Rerun the train if the tag should still ship; recurrence means a lifecycle guard is missing (issue #282)."
    elif [ "$deleted_count" -gt 0 ]; then
      echo "A stale draft means a \`gh release create\` step died between asset upload and publish — check the creating run's failed step. Recurrence means a lifecycle guard is missing (issue #282)."
    else
      # Findings are kept human drafts only (gh-236: cache lifecycle
      # traffic is excluded from the finding counters) — the create-death
      # prose would misdirect: nothing died and nothing failed to publish.
      echo "Kept human drafts above are listed, never deleted (E1) — delete by hand once done with them. Machine-loop artefact-cache drafts (\`ai-gh-*\`/\`ai-pr-*\`) are lifecycle-managed (gh-236): reclaimed when their ticket cycle closes, swept after 24h when the ticket stays open or its state is unknown."
    fi
    echo
    echo "---"
    echo "Auto-filed by the daily draft sweeper; auto-closes when a sweep finds nothing stale."
  } > "$body"
  existing=$(find_open_issue)
  # gh-2359 AC3: peers computed BEFORE the create (eventual consistency).
  peers=$(same_run_issues)
  if [ -n "$existing" ]; then
    gh issue comment "$existing" --repo "$repo" --body-file "$body" >/dev/null
    issue_action="commented on #$existing (still finding stale drafts)"
    # gh-3223: a second sweep run on the same tracker is the confirmation.
    bash "$gate_script" "$existing" --repo "$repo" \
      --reason confirm --signature "$title" >/dev/null 2>&1 || true
  else
    created_issue=$(gh issue create --repo "$repo" --title "$title" \
      --body-file "$body" --label bug --label "$label" --label needs-triage 2>/dev/null || true)
    issue_action="filed ${created_issue:-<issue creation failed>} (unassigned — needs-triage, gh-3223)"
    if [ -n "$created_issue" ]; then
      # gh-3223: a sweep finding is deterministic evidence (the swept list in
      # the body) and the sweep only runs on a live run — the non-empty
      # signal assigns now; any later sweep run confirms again (idempotent).
      bash "$gate_script" "${created_issue##*/}" --repo "$repo" \
        --reason create --signature "$title" >/dev/null 2>&1 || true
    fi
    if [ -n "$created_issue" ] && [ -n "$peers" ]; then
      # gh-2359 AC3: the sweep finding is filed from the same run as
      # another open issue (typically a leg failure) — cross-link so the
      # shared root is visible before anyone fixes each in parallel.
      peer_list=$(printf '%s' "$peers" | awk '{printf "%s#%s", (NR > 1 ? ", " : ""), $1}')
      gh issue comment "${created_issue##*/}" --repo "$repo" \
        --body "**Same-run cross-link (gh-2359):** same run as ${peer_list} — roots may be shared. One failing run can surface as several findings; check whether a single root cause covers them before fixing each in parallel." >/dev/null
      issue_action+=" + cross-linked with same-run issue(s) ${peer_list}"
    fi
  fi
  rm -f "$body"
else
  existing=$(find_open_issue)
  issue_action="none needed"
  if [ -n "$existing" ]; then
    # gh-2372: a twin-only sweep is clean (hygiene reclaims are not
    # findings) but the auto-close still names them — the reclaim must
    # never be invisible.
    close_note=""
    if [ "$twin_count" -gt 0 ]; then
      close_note=" Reclaimed $twin_count orphaned twin draft(s) (gh-2372) — routine hygiene, not a finding."
    fi
    if [ "$rv_reclaimed_count" -gt 0 ]; then
      close_note+=" Reclaimed $rv_reclaimed_count never-recovered failed-train staged draft(s) (gh-250) — routine hygiene, not a finding."
    fi
    if [ "$cb_reclaimed_count" -gt 0 ]; then
      close_note+=" Reclaimed $cb_reclaimed_count green fail-closed-train staged draft(s) (gh-2872 designed expiry, gh-3174) — routine hygiene, not a finding."
    fi
    gh issue close "$existing" --repo "$repo" \
      --comment "✅ sweep found nothing stale — auto-closing.$close_note" >/dev/null
    issue_action="auto-closed #$existing (clean sweep)"
  fi
fi

# ── job summary ────────────────────────────────────────────────────────────
{
  echo "### Release-draft sweeper"
  echo
  echo "Deleted **$deleted_count** stale pipeline-created draft(s) • reclaimed early: **$reclaimed_count** • twin reclaims (gh-2372): **$twin_count** • recovery-vessel reclaims (gh-250): **$rv_reclaimed_count** reclaimed, **$rv_kept_count** kept (train in flight) • fail-closed skipped-train reclaims (gh-2872/gh-3174): **$cb_reclaimed_count** • artefact-cache (gh-236): **$art_reclaimed_count** reclaimed at cycle end, **$art_swept_count** swept, **$art_kept_count** kept • failed tag trains named: **$failed_trains** • kept human drafts: **$(printf '%s' "$humans" | grep -c . || true)** • fresh (<$((max_age / 3600))h): **$fresh_count** • issue lifecycle: $issue_action"
} >> "${GITHUB_STEP_SUMMARY:-/dev/stdout}"

echo "sweeper: deleted=${deleted_tags# } reclaimed-early=${reclaimed_tags# } twins=${twin_tags# } human-kept=${human_tags# } fresh=$fresh_count art-reclaimed=${art_reclaimed_tags# } art-swept=${art_swept_tags# } art-kept=$art_kept_count vessels=${rv_reclaimed_tags# } vessels-kept=${rv_kept_tags# } fail-closed=${cb_reclaimed_tags# } issue=$issue_action"
