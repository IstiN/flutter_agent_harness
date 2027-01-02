#!/usr/bin/env bash
# Verify pub.dev serves the LATEST TAG version — the daily-publish pubdev
# leg's check (gh-1192, reworked gh-1522). Extracted verbatim from the
# inline step in daily-publish.yml so the classification is shell-harness
# testable (fake gh/curl fixtures, test/release_flow_race_test.dart).
#
# gh-1522: the git tag is the single source of truth — the committed
# pubspec carries the 0.0.0-dev placeholder, so the version under test is
# the LATEST REMOTE TAG (git ls-remote), never a file read. The retired
# bump-commit flow's «tag not cut yet / bump on main» states are gone:
# the version IS a tag that exists on the remote by construction, so the
# appear-wait branch is deleted as impossible.
#
# The ONLY publish path is the ci.yml tag job (pub.dev trusted publishing
# accepts OIDC only from tag-push runs — the release-event twin of a tag can
# never publish, #1368). This script VERIFIES pub.dev serves the tag
# version and, when behind, recovers by re-running the failed tag-push
# publish run — a rerun keeps the original push-tag event and OIDC claims.
# Unrecoverable states fail loudly and self-file an issue with a
# manual-publish instruction instead of silently hanging.
#
# gh-2675: the recovery runs in TWO escalation rungs, one full cycle each:
#   1. `gh run rerun --failed` — the targeted recovery for a run whose
#      publish job (or a gate leg) FAILED.
#   2. a FULL rerun (`gh run rerun`, no --failed) — only when rung 1
#      concluded GREEN but pub.dev still does not serve the version: the
#      publish job was never FAILED, it was SKIPPED (the fa#456 needs-red
#      transitive skip), and `--failed` does not revive skipped jobs —
#      the 2026-12-07 v1.0.849 class (degraded-runner gate-leg kill;
#      publish skipped; the --failed rerun goes green with publish still
#      skipped; pub.dev never catches up). The full rerun re-runs every
#      job including the skipped publish chain. Exactly ONE escalation:
#      a green full rerun that still does not publish is a genuine publish
#      defect, not a scheduling gap — the manual alarm, never a loop.
# On a RED conclusion of either rung the store is consulted BEFORE
# alarming (recover-if-published, gh-1522): the run verdict and pub.dev's
# truth can diverge — an unrelated leg re-flaking on a noisy neighbor
# leaves the rerun red while its publish job uploaded.
#
# States (gh-1192; refined by #1368 — the 2026-10-07 false alarm; gh-1522):
#   up-to-date          pub.dev already serves the latest tag version
#   release-in-flight   the publish outcome is NOT yet observable — neutral
#                       skip (no ::error::, no auto-filed issue); the next
#                       scheduled daily re-verifies. Covers:
#                         · tag exists but its ci.yml run is not visible yet
#                           and the tag is younger than the grace window
#                         · the tag's PUSH ci.yml run is queued/in_progress —
#                           the script waits up to RUN_TERMINAL_WAIT_SECS for
#                           a terminal state first (Never-again: the leg
#                           waits for the publish conclusion, with a
#                           timeout); past the budget the outcome stays
#                           unobserved and the skip stays neutral — runner
#                           starvation may hold a queued run for hours
#   recovered           the failed tag-push publish run was re-run and
#                       pub.dev caught up
#   publish-gate-held   the tag run is green but its publish job was
#                       SKIPPED by the gh-2872 ci-red fail-closed gate (an
#                       open ci-red issue blocks a whitelisted scope —
#                       publication is held BY DESIGN; the blocker issue
#                       is the single tracker, a rerun re-exports the same
#                       gate verdict, and a manual publish is impossible:
#                       pub.dev trusted publishing is OIDC-from-tag-push
#                       only). Neutral skip; publication resumes when the
#                       blocker issue(s) close, the next daily re-verifies
#                       (gh-3195).
#   private             publish_to: none — nothing to verify
# Alarms — each error says WHICH state (Never-again #2):
#   «never triggered (only release-event run(s) …)»  — pub.dev OIDC rejects
#                       release-event tokens, so those runs cannot publish
#   «never triggered (no run registered past the grace window)»
#   «publish did not upload» — the push run went green but pub.dev still
#                       serves the old version
#
# E4: the «re-push the tag» manual fix keeps working — a re-pushed old tag
# has a fresh run the moment it is visible, so the classification reads the
# run, never the stale tag age, and a completed fresh run verifies normally.
#
# gh-1561: the never-triggered arms first try to RE-ARM — the tag is
# force-re-pushed (SAME commit, fresh annotated tag object: a new tag-push
# event the leg could not otherwise produce) with the fa-release-bot App
# token (RELEASE_APP_TOKEN — the only credential class whose pushes
# cascade, gh-1172), and the fresh push run re-enters this flow. A push run
# that completes during the leg re-reads pub.dev before any «did not
# upload» verdict — the start-of-leg read is stale for it. Without the
# token the manual-re-push alarms stay exactly as they were.
#
# E2: only the LATEST tag is evaluated; stale older tags are out of scope.
set -euo pipefail

repo="${GITHUB_REPOSITORY:?GITHUB_REPOSITORY must be set}"
out="${GITHUB_OUTPUT:?GITHUB_OUTPUT must be set}"
# The gh-3195 classification consults the gh-2872 gate reader (same
# checkout, scripts/ci_red_gate.sh).
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
grace="${RELEASE_FLIGHT_GRACE_SECS:-900}" # AC1: «no run at all» window bound
read_sleep="${PUBDEV_READ_SLEEP_SECS:-10}"  # test seam (production: 10s)
poll_sleep="${PUBDEV_POLL_SLEEP_SECS:-20}"  # test seam (production: 20s)
run_terminal_wait="${RUN_TERMINAL_WAIT_SECS:-900}"  # wait for the tag run to go terminal
max_polls="${PUBDEV_MAX_POLLS:-90}"         # iteration cap (bounds the waits in tests)
#
# Budget vs the pubdev leg's 60m ceiling (daily-publish.yml): the waits can
# STACK — terminal-wait 900s + bounded rerun watch 900s + post-rerun verify
# poll 600s ≈ 40m of the 60m wall (checkout + the spaced reads take ~2m
# more), so the rerun watch is capped at 15m, not 20m. gh-2675: a skipped-
# publish escalation adds a SECOND cycle (watch 900s + poll 600s) — past the
# 60m wall the leg is killed mid-escalation, which is safe by construction:
# the full rerun continues server-side; once it concludes, the next daily
# either sees pub.dev caught up (up-to-date) or meets the manual alarm (a
# green full rerun that still did not publish is a genuine publish defect,
# never rescheduled forever). A job killed at 60m is a CANCELLED leg the
# report files as a watcher death — the «past any budget → neutral skip,
# never an error» guarantee must survive end-to-end (#1370 review).

emit() { printf '%s\n' "$1" >> "$out"; }

# poll_attempts: iteration count for a bounded wait — a sleep-based budget
# (wait/sleep, capped), or the fixed cap when sleeps are disabled in tests.
poll_attempts() { # $1 = wait seconds
  local a
  if [ "${poll_sleep}" -gt 0 ]; then
    a=$(( $1 / poll_sleep ))
  else
    a="$max_polls"
  fi
  if [ "$a" -gt "$max_polls" ]; then a="$max_polls"; fi
  if [ "$a" -lt 1 ]; then a=1; fi
  echo "$a"
}

# gh-1522: the version under test is the LATEST REMOTE TAG — the committed
# pubspec is the 0.0.0-dev placeholder. The `pubspec=` output key name is
# kept (daily-publish report consumers read it), its value is the tag
# version. No remote tags → nothing has ever been released → up-to-date.
latest_remote_tag=$(git ls-remote --tags origin 'refs/tags/v*' 2>/dev/null \
  | grep -v '\^' | awk '{print $2}' | sed 's|refs/tags/||' \
  | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -1 || true)
pubspec="${latest_remote_tag#v}"
emit "pubspec=$pubspec"
emit "published=" # re-exported below after query

if grep -q '^publish_to: *none' pubspec.yaml; then
  emit "status=private"
  echo "::notice::pubspec declares publish_to: none — package is private, nothing to verify on pub.dev"
  exit 0
fi

if [ -z "$pubspec" ]; then
  emit "status=up-to-date"
  echo "::notice::no vX.Y.Z tags on the remote — nothing has been released yet, nothing to verify on pub.dev"
  exit 0
fi

# pub.dev API reads lag minutes behind a fresh publish (CDN replicas) — a
# single stale read must not send us into recovery. Three spaced reads, take
# the newest by version. Fails (non-zero) when the API is unreachable —
# callers decide whether that is fatal.
read_published_version() {
  local acc="" v attempt ok=1
  for attempt in 1 2 3; do
    if v=$(curl -fsS --retry 3 \
      https://pub.dev/api/packages/flutter_agent_harness | jq -r '.latest.version'); then
      ok=0
    fi
    acc=$(printf '%s\n%s\n' "$acc" "$v" | sed '/^$/d' | sort -V | tail -1)
    [ "$attempt" = 3 ] || sleep "$read_sleep"
  done
  # gh-1561 rework (review thread 8): a command-substitution subshell does
  # NOT inherit set -e (inherit_errexit is off), so a failing loop would
  # silently fall through to the printf — propagating an empty read into
  # the classification. Return the failure explicitly; callers decide.
  [ "$ok" -eq 0 ] || return 1
  printf '%s' "$acc"
}

# Poll until the API catches up. The rerun's publish job already
# verified 'pub.dev verified: flutter_agent_harness <v>' itself;
# a single read 52s later hit a stale replica and false-errored
# the whole leg (2026-09-28 daily run) — match the publish job's
# poll approach: up to 10 min. Returns 0 the moment the version
# lands; $published2 holds the last read.
# (Defined BEFORE the success branch: the gh-3195 gate-clear recovery
# calls settle_recovery → poll_caught_up from the success branch, and a
# bash function definition only exists once the reader has passed it.)
poll_caught_up() {
  published2=""
  for attempt in $(seq 1 30); do
    published2=$(curl -fsS --retry 3 \
      https://pub.dev/api/packages/flutter_agent_harness | jq -r '.latest.version')
    [ "$published2" = "$pubspec" ] && return 0
    echo "pub.dev API still serves '$published2' (want $pubspec, attempt $attempt/30)"
    sleep "$poll_sleep"
  done
  return 1
}

# Post-rerun outcome classifier (gh-3195): shared by the gh-2675 rung-2
# escalation and the gate-clear revival of a skipped publish chain. The
# store governs (gh-1522) — a red rerun whose publish job still uploaded
# recovers; a green rerun that still did not upload is the manual alarm
# (exactly one escalation, never a loop). Every path EXITS.
settle_recovery() {
  if [ "$conclusion" != "success" ]; then
    echo "::warning::rerun of the $tag publish run failed ($conclusion) — checking pub.dev before alarming"
  fi
  if poll_caught_up; then
    emit "published=$published2"
    emit "status=recovered"
    echo "::notice::recovered — re-ran the $tag publish run, pub.dev now serves $pubspec"
    exit 0
  fi
  emit "published=$published2"
  if [ "$conclusion" != "success" ]; then
    echo "::error::rerun of the $tag publish run failed ($conclusion) and the pub.dev API still serves $published2 after 10 min, not $pubspec — manual recovery needed: https://github.com/$repo/actions/runs/$run_id"
    exit 1
  fi
  echo "::error::rerun went green but the pub.dev API keeps serving $published2 after 10 min, not $pubspec — publish did not upload; manual publish needed"
  exit 1
}

# One recovery cycle: rerun the run ([$1] = "--failed" or "" for a FULL
# rerun), watch it to a terminal state (bounded), and leave the outcome in
# $rstatus/$conclusion. A rerun that cannot START fails loud (#1370
# review); a rerun still executing past the watch is a neutral skip — the
# next scheduled daily re-verifies while the rerun continues server-side.
# (Defined BEFORE the success branch: the gh-3195 gate-clear revival calls
# it from the success path, and a bash function definition only exists
# once the reader has passed it.)
recover_cycle() {
  if [ -n "${1:-}" ]; then
    if ! gh run rerun "$run_id" --repo "$repo" --failed 2>/dev/null; then
      echo "::error::could not start the rerun of the $tag publish run ($run_id, concluded $conclusion) — manual recovery needed: https://github.com/$repo/actions/runs/$run_id"
      exit 1
    fi
  else
    if ! gh run rerun "$run_id" --repo "$repo" 2>/dev/null; then
      echo "::error::could not start the full rerun of the $tag publish run ($run_id) — manual recovery needed: https://github.com/$repo/actions/runs/$run_id"
      exit 1
    fi
  fi
  sleep "$poll_sleep"
  # Bounded watch — the leg's 60m ceiling must survive appear-wait + rerun +
  # post-verify (thread: budget arithmetic); `timeout` is absent on some
  # dev hosts (macOS/BSD), fall back to the unbounded watch there.
  if command -v timeout >/dev/null 2>&1; then
    timeout 900 gh run watch "$run_id" --repo "$repo" --exit-status --interval 60 >/dev/null 2>&1 || true
  else
    gh run watch "$run_id" --repo "$repo" --exit-status --interval 60 >/dev/null 2>&1 || true
  fi
  rstatus=$(gh run view "$run_id" --repo "$repo" --json status --jq .status 2>/dev/null || echo unknown)
  conclusion=$(gh run view "$run_id" --repo "$repo" --json conclusion --jq .conclusion 2>/dev/null || echo unknown)
  if [ "$rstatus" != "completed" ]; then
    # The bounded watch lapsed (or the API blipped) with the rerun still
    # executing — outcome unobserved: neutral skip, the next daily re-verifies.
    in_flight "rerun of the $tag publish run is $rstatus — outcome unobserved, not failed"
  fi
}

# Top of the leg — the pre-PR inline loop ran in the main shell under
# set -e: one failed read exited the leg loudly. Preserve that (thread 8):
# NO data must never classify, and never drive rerun/re-arm recovery.
published=$(read_published_version) || {
  echo "::error::pub.dev API unreachable — cannot classify"
  exit 1
}
emit "published=$published"
echo "pubspec=$pubspec published=$published"
newest=$(printf '%s\n%s\n' "$pubspec" "$published" | sort -V | tail -1)
if [ "$newest" = "$published" ]; then
  emit "status=up-to-date"
  echo "::notice::pub.dev already serves $published"
  exit 0
fi

# Behind: classify the tag's publish state before reaching for recovery.
tag="v$pubspec"

in_flight() { # $1 = human reason — the outcome is UNOBSERVED, never an alarm
  emit "status=release-in-flight"
  echo "::notice::skipped: release in flight — $1; the next scheduled daily re-verifies."
  exit 0
}

never_triggered() { # $1 = which state — nothing publishable is in flight
  echo "::error::$tag has no ci.yml run — the tag-publish never triggered ($1). Manual fix: re-push the tag (git push origin $tag --force) or run ci.yml on the tag ref."
  exit 1
}

# gh-1561: re-arm a tag whose push twin never fired. Recreate the annotated
# tag object on the SAME commit (new tagger date -> new oid -> the ref
# update fires a real tag-push event, which a same-oid push never would)
# and force-push it with the App token. The commit is read from the remote
# tag and pushed back unchanged — the re-arm never moves what the tag
# points at, only re-announces it. RELEASE_APP_PUSH_URL overrides the push
# destination (test seam; production derives it from RELEASE_APP_TOKEN).
rearm_tag() {
  if [ -z "${RELEASE_APP_TOKEN:-}" ]; then
    echo "RELEASE_APP_TOKEN not set — cannot re-arm $tag automatically (a GITHUB_TOKEN push cannot cascade); manual re-push required"
    return 1
  fi
  local commit
  commit=$(git rev-parse "$tag^{commit}" 2>/dev/null) || return 1
  git -c user.name='fa-release-bot[bot]' \
      -c user.email='fa-release-bot[bot]@users.noreply.github.com' \
      tag -a -f "$tag" "$commit" \
      -m "Release $tag (re-armed: the original push never triggered a ci.yml run)" \
    || return 1
  git push --force \
    "${RELEASE_APP_PUSH_URL:-https://x-access-token:${RELEASE_APP_TOKEN}@github.com/${repo}.git}" \
    "refs/tags/$tag" \
    || return 1
  echo "re-armed $tag at ${commit:0:12} (same commit, fresh tag object) — waiting for the fresh push run to register"
}

# The tag's ci.yml runs. Only PUSH-event runs can publish in THIS repo: the
# publish job's `if` requires `github.event_name == 'push'` (#1368 — the
# release arm is gone; pub.dev OIDC accepts push/workflow_dispatch tokens,
# but a rerun keeps the original event, so re-running a dispatch twin would
# still not publish). Classification and recovery use a push run, never the
# release twin. One list read, filtered locally.
fetch_runs() {
  gh run list --repo "$repo" --workflow ci.yml \
    --branch "$tag" --limit 20 \
    --json databaseId,status,conclusion,event
}
push_run_of() { # $1 = runs JSON array
  jq -c 'map(select(.event == "push")) | .[0] // empty' <<<"$1"
}
any_run_of() { # $1 = runs JSON array
  jq -c '.[0] // empty' <<<"$1"
}

# Tag presence + age. creatordate = the annotated tag's tagger date (the
# moment auto_release.sh cut it); a lightweight tag falls back to its commit
# date. The timestamp is sampled per call — after a wait a just-pushed tag
# must not read as a negative age (#1370 review).
read_tag_age() {
  if git ls-remote --exit-code --tags origin "refs/tags/$tag" >/dev/null 2>&1; then
    git fetch -q --depth 1 origin "refs/tags/$tag:refs/tags/$tag"
    echo "$(( $(date +%s) - $(git for-each-ref "refs/tags/$tag" --format='%(creatordate:unix)') ))"
  fi
}
tag_age=$(read_tag_age)

# gh-1522: the version IS the latest remote tag, so the tag exists by
# construction — a missing tag here means it was deleted between the
# ls-remote above and this read (or a transient fetch failure). That is
# unobserved, not an alarm: neutral skip, the next daily re-verifies.
if [ -z "$tag_age" ]; then
  in_flight "$tag is not visible (deleted mid-run or a transient fetch failure)"
fi

runs_json=$(fetch_runs)
tag_run=$(push_run_of "$runs_json")
if [ -z "$tag_run" ]; then
  # AC1 — the 2026-10-03 #1189 false positive: between `git push <tag>` and
  # the tag's ci.yml run becoming visible there is a seconds-to-minutes
  # window (tag 05:32, verify 05:35 read «no run», the healthy run
  # completed 05:37). auto_release.sh cuts the GitHub Release concurrently
  # with the tag push, so the RELEASE twin can register while the push twin
  # has not — the grace window governs before ANY «never triggered» verdict
  # (#1370 review r2): a young tag is release-in-flight, full stop.
  if [ "$tag_age" -lt "$grace" ]; then
    in_flight "$tag exists (${tag_age}s old < ${grace}s grace) but its push ci.yml run is not visible yet"
  fi
  # Review thread 2 (E4 residual): a freshly re-pushed tag takes seconds to
  # register in the API — an operator re-pushing while this leg sits between
  # its `git ls-remote` and the read above must not trip «never triggered»
  # once. One spaced re-read; alarm only if it is empty too.
  sleep "$read_sleep"
  runs_json=$(fetch_runs)
  tag_run=$(push_run_of "$runs_json")
  if [ -n "$tag_run" ]; then
    echo "::notice::$tag's ci run registered between the reads — continuing with it"
  fi
fi
if [ -z "$tag_run" ]; then
  # Past the grace window and both reads saw no push run.
  reason="no run registered past the ${grace}s grace window"
  if [ -n "$(any_run_of "$runs_json")" ]; then
    # Non-push run(s) only: the publish job fires on push-event tag runs
    # (#1368) and a rerun keeps the original event — re-running these can
    # never publish either.
    reason="only non-push run(s) exist — the publish job fires on push-event tag runs only"
  fi
  # gh-1561 (the 2026-10-12 v1.0.557 class): the App-token tag push from
  # ci.yml's release job LANDED (tag + release both registered) but its
  # push twin never fired, and a release-API tag (server-side creation)
  # never fires a push event at all. Re-arm before alarming (see above).
  if rearm_tag; then
    # A fresh tag-push run takes tens of seconds to register — one 10s
    # re-read would alarm (and self-file a «re-push the tag» issue!)
    # exactly when the self-heal worked. Bounded registration wait instead;
    # past it the outcome is UNOBSERVED, never failed (#1370 doctrine):
    # neutral skip — the next daily re-verifies the run the re-arm left
    # behind (E4: a completed fresh run verifies normally).
    registration_reads="${REARM_REG_READS:-6}"
    attempt=1
    while [ "$attempt" -le "$registration_reads" ]; do
      sleep "$read_sleep"
      # Same doctrine as the terminal-wait loop below (#1370 review —
      # gh-1561 rework, thread 9): a transient gh/network failure reads as
      # «still pending», never kills the leg under set -e mid-self-heal.
      # The failed read still consumes the attempt.
      if ! runs_json=$(fetch_runs); then
        echo "transient gh failure reading the run list (attempt $attempt/$registration_reads)"
        attempt=$(( attempt + 1 ))
        continue
      fi
      tag_run=$(push_run_of "$runs_json")
      [ -n "$tag_run" ] && break
      attempt=$(( attempt + 1 ))
    done
    if [ -n "$tag_run" ]; then
      echo "::notice::$tag re-armed — its fresh push ci.yml run registered, continuing with it"
    fi
    if [ -z "$tag_run" ]; then
      in_flight "$tag was re-armed by this leg but its fresh push run has not registered yet — outcome unobserved, the next daily re-verifies"
    fi
  fi
  if [ -z "$tag_run" ]; then
    # AC2 — no push run (e.g. a GITHUB_TOKEN push cannot cascade) and the
    # re-arm could not run or push (no token, push rejected): the manual
    # alarm, text unchanged.
    never_triggered "$reason"
  fi
fi
run_id=$(jq -r '.databaseId' <<<"$tag_run")
emit "run_url=https://github.com/$repo/actions/runs/$run_id"

status=$(jq -r '.status' <<<"$tag_run")
if [ "$status" != "completed" ]; then
  # Never-again #1 (#1368): the leg WAITS for the tag run to reach a terminal
  # state (bounded) before classifying, instead of skipping on the first
  # pending read. Once the budget lapses the outcome is still unobserved —
  # stay neutral (runner starvation can hold a queued run for hours; the
  # next daily re-verifies).
  echo "tag run $run_id is $status — waiting up to ${run_terminal_wait}s for a terminal state"
  attempts=$(poll_attempts "$run_terminal_wait")
  attempt=1
  while [ "$attempt" -le "$attempts" ]; do
    sleep "$poll_sleep"
    # A transient gh/network failure must read as «still pending», never
    # kill the leg under set -e (#1370 review — this loop is the most
    # fault-exposed network path in the file).
    if ! status=$(gh run view "$run_id" --repo "$repo" --json status --jq .status 2>/dev/null); then
      echo "transient gh failure polling run $run_id (attempt $attempt/$attempts)"
      attempt=$(( attempt + 1 ))
      continue
    fi
    [ "$status" = "completed" ] && break
    attempt=$(( attempt + 1 ))
  done
  if [ "$status" != "completed" ]; then
    in_flight "tag run $run_id is still $status after ~${run_terminal_wait}s — publish outcome unobserved, not failed"
  fi
fi
conclusion=$(gh run view "$run_id" --repo "$repo" --json conclusion --jq .conclusion 2>/dev/null || echo unknown)

if [ "$conclusion" = "success" ]; then
  # The run may have completed DURING this leg (a re-armed tag, or the E4
  # operator re-push): its publish job verifies pub.dev itself before going
  # green, so the start-of-leg read is stale — re-read before any verdict
  # (gh-1561). A blipping API yields an empty read: outcome UNOBSERVED —
  # neutral skip, never a false green and never a false «did not upload».
  fresh=$(read_published_version) || fresh=""
  if [ -z "$fresh" ]; then
    in_flight "the $tag push run succeeded but the pub.dev API is unreachable — outcome unobserved, the next daily re-verifies"
  fi
  if [ "$fresh" = "$pubspec" ]; then
    emit "published=$fresh"
    emit "status=up-to-date"
    echo "::notice::the $tag push run completed and pub.dev now serves $fresh"
    exit 0
  fi

  # gh-3195: a GREEN run does not prove the publish job RAN — the gh-2872
  # ci-red fail-closed gate SKIPS it (a skip never reddens the run) while
  # any ci-red issue is open, and the fa#456 needs graph can skip it
  # transitively. «publish did not upload» is only true when the job
  # actually ran; read the job's own conclusion first.
  publish_conclusion=$(gh run view "$run_id" --repo "$repo" --json jobs \
    --jq '[.jobs[] | select(.name == "Publish to pub.dev")][0].conclusion' \
    2>/dev/null) || publish_conclusion=""
  if [ "$publish_conclusion" = "skipped" ]; then
    gate_out="$(mktemp)"
    gate_err="$(mktemp)"
    # The gh-2872 gate reader never exits non-zero and fail-opens on any
    # read error — its «fail-open, every scope runs» warning is the marker.
    # Job permissions here match the sibling dispatch legs that already run
    # this exact reader (contents:read + actions:write — proven to read
    # issues there). Output keys of interest: publish_fail_closed,
    # blockers («2910:macos,provenance,publish»).
    if bash "$script_dir/ci_red_gate.sh" "$gate_out" 2>"$gate_err" \
      && grep -q '^publish_fail_closed=' "$gate_out" \
      && ! grep -q 'fail-open' "$gate_err"; then
      gate_holds="$(sed -n 's/^publish_fail_closed=//p' "$gate_out")"
      gate_blockers="$(sed -n 's/^blockers=//p' "$gate_out")"
      if [ "$gate_holds" = "true" ]; then
        # The publish path is held fail-closed BY DESIGN (gh-2872 AC4/D4):
        # the blocker issue is the single tracker (AC5 — no new issue, the
        # skipped leg is not a failure), a rerun cannot help (the gate job
        # re-exports the same verdict), and a manual publish is impossible
        # (pub.dev trusted publishing is OIDC-from-tag-push only). Neutral
        # skip: publication resumes when the blocker issue(s) close; the
        # next daily re-verifies (E9).
        emit "published=$fresh"
        emit "status=publish-gate-held"
        echo "::notice::skipped: publication is held fail-closed by the gh-2872 ci-red gate (open ci-red blocker(s): ${gate_blockers:-unknown}) — publish resumes when the blocker issue(s) close; the next daily re-verifies."
        exit 0
      fi
      # Skipped by the gate THEN, gate CLEAR now (the blocker closed after
      # the tag ran): the skip is revivable — gh-2675 rung 2, a FULL rerun
      # re-runs every job including the skipped publish chain.
      echo "::warning::$tag's publish job was skipped (ci-red gate clear now) — escalating to a full rerun to revive the skipped publish chain (gh-2675)"
      recover_cycle
      settle_recovery
    fi
    # The skip's cause is UNOBSERVED (the gate read failed fail-open, or
    # could not produce a verdict): neutral, never a false «did not
    # upload» — the next daily re-verifies.
    in_flight "the $tag run is green but its publish job was SKIPPED and the skip cause is unobserved (the ci-red gate read failed) — the next daily re-verifies"
  fi
  if [ -z "$publish_conclusion" ] || [ "$publish_conclusion" = "null" ]; then
    in_flight "the $tag run is green but its publish job conclusion is unreadable (the jobs read failed or the job name drifted) — outcome unobserved, the next daily re-verifies"
  fi
  # Push run went green, the publish job RAN, pub.dev still serves $fresh
  # — not recoverable by rerunning.
  echo "::error::tag run for $tag succeeded but pub.dev still serves $fresh (was $published) — publish did not upload. Manual publish needed (see issue)."
  exit 1
fi

echo "tag run $run_id concluded $conclusion — re-running its failed jobs (keeps the original tag-push event/OIDC claims)"

recover_cycle --failed
if [ "$conclusion" != "success" ]; then
  echo "::warning::rerun of the $tag publish run failed again ($conclusion) — checking pub.dev before alarming (the store, not the run verdict, is the source of truth, gh-1522)"
fi
# pub.dev is the designed source of truth for this leg (gh-1522): the rerun
# can conclude RED while its publish job still uploaded — an unrelated leg
# re-flaking on a noisy neighbor is exactly the gh-2675 incident class, and
# the old (pre-gh-2675) flow recovered here. Never alarm while the store
# already serves the tag version.
if poll_caught_up; then
  emit "published=$published2"
  emit "status=recovered"
  echo "::notice::recovered — re-ran the $tag publish run, pub.dev now serves $pubspec"
  exit 0
fi
if [ "$conclusion" != "success" ]; then
  emit "published=$published2"
  echo "::error::rerun of the $tag publish run failed again ($conclusion) and the pub.dev API still serves $published2 after 10 min, not $pubspec — manual recovery needed: https://github.com/$repo/actions/runs/$run_id"
  exit 1
fi

# gh-2675: the --failed rerun concluded GREEN but pub.dev still does not
# serve the version — the publish job never re-ran (skipped, not failed:
# --failed cannot revive a skipped job). Escalate once to a FULL rerun so
# the skipped publish chain re-runs too.
echo "::warning::$tag rerun went green but pub.dev still serves $published2 — the publish job was skipped, not failed (needs-red transitive skip, fa#456); escalating to a full rerun"
recover_cycle
# Same doctrine as rung 1: the store governs. A red full rerun whose
# publish job still uploaded (e.g. the publish step itself succeeded while
# a re-flaked leg went red) recovers instead of false-alarming.
settle_recovery
