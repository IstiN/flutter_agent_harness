#!/usr/bin/env bash
# Copyright (c) 2026, the Flutter Agent Harness authors.
# Use of this source code is governed by a MIT license that can be found
# in the LICENSE file.
#
# release_macos_app_assets.sh — the gh-2718 macOS app set contract: the
# single source of truth for WHICH assets the macOS desktop app ships and
# WHO waits for them on a tag train.
#
# gh-2718: the daily build-macos pre-stager (release-macos, gh-2050
# RELEASE_GATE_PUBLISHED_SKIP=1) loses the publish race every day. The tag
# train's release-provenance publishes the derived tag's draft as soon as
# the required CLI/web/extension/windows set lands (~1 h), while the
# self-hosted fa-m5 mac leg serializes arm64 + x86_64 + notarization
# (~90 min) before its attach runs. The gh-2042 immutability gate then
# refuses the late `fa-*` attach on the PUBLISHED release and the gh-2050
# knob turns the refusal into a green whole-call skip: the release ships
# Windows only, every day, and `latest-mac.yml` (the macOS auto-update
# feed) degrades with the download page.
#
# The fix (this script + the ci.yml macos-app / macos-app-gate jobs): the
# train WAITS — bounded — for the mac set before it collects + signs +
# publishes, and a miss is a LOUD RED, never a green skip:
#   macos-app (this script's `run`): probe the draft → already there: no-op
#     (the daily pre-stager won); a build-macos run already in flight
#     whose derived tag is THIS tag: adopt-watch it READ-ONLY (gh-1903:
#     queued siblings are normal operation, nothing is ever cancelled);
#     otherwise — no producer, a producer deriving ANOTHER tag, or a
#     dead producer (gh-2792: the daily pre-stager is dispatched on main
#     and derives latest-tag+1, so with 2+ concurrent trains it can never
#     deliver to every in-flight train's tag; the ref-blind watch burned
#     155 of 200 min on a foreign producer before dispatching into a
#     remainder no ~160-min fa-m5 child fits) — dispatch build-macos.yml
#     pinned to THIS tag (-f version=<tag> -f create_release=true, the
#     gh-2637 windows-app precedent) via dispatch_and_watch.sh — the child's
#     own release-macos leg attaches through the gh-2042 gate onto the
#     still-draft release (a foreign producer is never cancelled — our
#     child queues behind it, gh-1903). Bounded by the JOB's timeout-
#     minutes (360, gh-2792: #351 sizing — the own child's server-side
#     worst case 335m + margin, and the realistic foreign-remainder +
#     own-child shape ≈ 320m): a dead/hung fa-m5 delays the train, it can
#     never hold it hostage — the CLI/web/extension train always publishes
#     (release_required_assets.txt header invariant intact; DMGs
#     deliberately stay OUT of the required set).
#   release-provenance needs macos-app for ORDERING ONLY (its `if` stays
#     binaries-keyed): the pre-publish draft window now covers the mac
#     attach, so `sha256sum fa-*` signs the DMGs with everything else — no
#     signed-checksums drift, gh-2042 AC1 intact (attach ≤ publish).
#   macos-app-gate (this script's `post-publish-gate`): post-publish probe;
#     a set missing from the PUBLISHED release reds the train with the
#     remediation pointer (immutability: nothing can attach post-publish;
#     the next train re-ships). An old tag's re-sign remediation
#     (published-immutable outcome) passes — that miss is not this run's.
#
# Subcommands:
#   expected <tag>
#       Print the 13 asset names release-macos attaches today — 4 versioned
#       DMGs (fa-macos-{arm64,x86_64}-<ver>.dmg, the no-sandbox twins), 4
#       versioned auto-update zips (*-mac.zip), latest-mac.yml, and the 4
#       stable-named copies fa1.dev's resolver prefers (site/dl.js). One
#       name per line on stdout, nothing else.
#   missing <tag>
#       Print the missing names of that set. rc 0 = complete, 1 = missing,
#       2 = the release state is UNDETERMINABLE (API failure) — callers
#       that must never judge on a blip fail closed on 2. A NOT_FOUND
#       release is NOT an API failure: it means the set is absent and the
#       draft is still pending (nothing lazy-created it yet), so it lists
#       the full set and exits 1 like any other miss.
#   run <tag> [outcome-file]
#       The macos-app job body (see above). Writes EXACTLY one
#       `outcome=<o>` line to outcome-file (stdout when omitted):
#         already-attached    rc 0 — the set is on the draft/release
#         published-immutable rc 0 — the release is already PUBLISHED and
#                               lacks the set: gh-2042 leaves nothing to
#                               attach (dispatching would be a 90-min
#                               no-op); the gate judges
#         attached            rc 0 — the wait (adopted or dispatched)
#                               landed the set
#         missed              rc 1 — the watcher failed / the poll budget
#                               exhausted without the set / the probe was
#                               genuinely undeterminable twice
#       A NOT_FOUND release (rc 3 from the probe) is NOT missed: it is the
#       "draft pending" shape every non-first train of the day is in when
#       this job starts (nothing has lazy-created the draft yet) — the
#       flow falls through to adopt-or-dispatch and the dispatched
#       create_release=true child creates the draft at attach time.
#   post-publish-gate <tag> --waited-outcome <outcome>
#       The macos-app-gate job body: pass (rc 0) when the set is on the
#       release or the miss is published-immutable; RED (rc 1) with
#       ::error:: otherwise — including an undeterminable probe (fail
#       closed), a NOT_FOUND release (post-provenance the release object
#       must exist), and an unknown/empty waited-outcome (the wait job
#       timed out: bounded-wait expired, publish proceeded without the
#       set). The published-immutable PASS also covers a manually
#       published draft lacking the set on the release-event arm — that is
#       the old-tag re-sign remediation contract, not this train's miss.
#
# Env: GITHUB_REPOSITORY, GH_TOKEN/GITHUB_TOKEN,
#      FA_POLL_SECONDS (default 60 — the probe cadence),
#      FA_MAX_POLLS (default 1000 — test/self-hosted backstop; in CI the
#      FA_ADOPT_UNKNOWN_MAX_POLS (default 8 — the adopt-wait grace for a
#      producer whose derived tag is not yet observable: the version job
#      needs ~4 min for the blobless checkout + derive, run 4998329026;
#      past the grace the producer stops blocking the dispatch — a bound,
#      never a cancel, gh-1903),
#      job's timeout-minutes is the real bound, gh-1903: never cancel),
#      FA_DISPATCH_WATCHER (default scripts/dispatch_and_watch.sh; test
#      shim).
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
watcher="${FA_DISPATCH_WATCHER:-$script_dir/dispatch_and_watch.sh}"
poll="${FA_POLL_SECONDS:-60}"
max_polls="${FA_MAX_POLLS:-1000}"
adopt_unknown_max="${FA_ADOPT_UNKNOWN_MAX_POLS:-8}"
child_workflow="build-macos.yml"
child_title='build-macos (create_release=true)'

# ── producer classification (gh-2792) ──────────────────────────────────────
# A build-macos run declares the tag it produces in its "Derive version"
# job log: "Using manual version: vX.Y.Z" (a pinned dispatch — the train's
# own child) or "Previous tag: … → auto-increment to vX.Y.Z" (the daily
# pre-stager, dispatched on main and deriving latest-tag+1 itself — head
# branch correlation cannot identify its target, the log line is the first
# observable verdict, ~4 min after dispatch). gh-2792 (run 4996821771): the
# ref-blind adopt-watch counted a FOREIGN producer — the daily child was
# building v1.0.891 while train v1.0.890 waited — for 155 of its 200
# budgeted minutes, then dispatched into a remainder no ~160-min fa-m5
# child fits. The watch corelates now; the verdict stays the asset probe.
pending_runs() { # print the databaseIds of in-flight/queued build-macos runs
  gh run list --repo "$repo" --workflow "$child_workflow" \
    --status in_progress --limit 20 --json databaseId \
    --jq '.[].databaseId' 2>/dev/null || :
  gh run list --repo "$repo" --workflow "$child_workflow" \
    --status queued --limit 20 --json databaseId \
    --jq '.[].databaseId' 2>/dev/null || :
}

producer_class() { # producer_class <run-id> <cache-dir> <tag>
  # → ours | foreign | undetermined (stdout). Cached per run: a derived
  # tag never changes, a dead producer never revives.
  local run="$1" cache="$2" tag="$3"
  local row job status conclusion log derive rc
  if [ -s "$cache/$run.class" ]; then
    cat "$cache/$run.class"
    return 0
  fi
  row="$(gh run view "$run" --repo "$repo" --json jobs \
    --jq '.jobs[] | select(.name == "Derive version") | "\(.databaseId)|\(.status)|\(.conclusion // "-")"' 2>/dev/null | head -1)" || row=""
  job="${row%%|*}"
  if [ -n "$row" ] && [ -n "$job" ]; then
    status="${row#*|}"
    conclusion="${status#*|}"
    status="${status%%|*}"
    if [ "$conclusion" != "-" ] && [ "$conclusion" != "success" ]; then
      # Failed/canceled version job — the child dies before it builds:
      # it can never deliver anything, not even after a grace.
      printf 'foreign\n' > "$cache/$run.class"
    else
      rc=0
      log="$(gh run view "$run" --repo "$repo" --job "$job" --log 2>/dev/null)" || rc=1
      [ "$rc" -eq 0 ] || log=""
      # Only the real output lines carry a literal version — the echoed
      # script-source lines say "$TAG"/"$LATEST" and cannot match.
      derive="$(printf '%s\n' "$log" \
        | sed -nE 's/.*Using manual version: (v[0-9]+\.[0-9]+\.[0-9]+).*/\1/p' \
        | tail -1)"
      if [ -z "$derive" ]; then
        derive="$(printf '%s\n' "$log" \
          | sed -nE 's/.*auto-increment to (v[0-9]+\.[0-9]+\.[0-9]+).*/\1/p' \
          | tail -1)"
      fi
      if [ -n "$derive" ]; then
        if [ "$derive" = "$tag" ]; then
          printf 'ours\n' > "$cache/$run.class"
        else
          printf 'foreign\n' > "$cache/$run.class"
        fi
      fi
      # else: the job is still running or its log is not observable yet —
      # stays undetermined (the caller's grace decides; a completed job
      # whose log lags a few seconds must not be judged dead on a blip).
    fi
  fi
  if [ -s "$cache/$run.class" ]; then
    cat "$cache/$run.class"
    return 0
  fi
  printf 'undetermined\n'
}

usage() {
  echo "usage: $0 expected <tag>" >&2
  echo "       $0 missing <tag>" >&2
  echo "       $0 run <tag> [outcome-file]" >&2
  echo "       $0 post-publish-gate <tag> --waited-outcome <outcome>" >&2
  exit 2
}

[ "${1:-}" = expected ] || [ "${1:-}" = missing ] || [ "${1:-}" = run ] \
  || [ "${1:-}" = post-publish-gate ] || usage
sub="$1"
shift

repo="${GITHUB_REPOSITORY:?GITHUB_REPOSITORY must be set}"

# ── the 13-name set (AC of gh-2718: exactly what release-macos attaches) ──
expected_names() {
  local tag="$1" v="${1#v}"
  cat <<EOF
fa-macos-arm64-$v.dmg
fa-macos-x86_64-$v.dmg
fa-macos-nosandbox-arm64-$v.dmg
fa-macos-nosandbox-x86_64-$v.dmg
fa-macos-arm64-$v-mac.zip
fa-macos-x86_64-$v-mac.zip
fa-macos-nosandbox-arm64-$v-mac.zip
fa-macos-nosandbox-x86_64-$v-mac.zip
fa-macos-arm64-mac.zip
fa-macos-x64-mac.zip
fa-nosandbox-macos-arm64.dmg
fa-nosandbox-macos-x86_64.dmg
latest-mac.yml
EOF
}

DRAFT=""      # true | false | absent | "" (undeterminable)
ATTACHED=""   # newline-separated asset names
probe_release() { # probe_release <tag> — rc 0 ok, 2 undeterminable, 3 absent
  local tag="$1" json draft err rc
  err="$(mktemp)"
  # Every capture is `|| return/-guarded`: probe_release must stay
  # set-e-safe when its callers invoke it bare (the `missing` subcommand).
  rc=0
  json="$(gh release view "$tag" --repo "$repo" --json isDraft,assets 2>"$err")" || rc=$?
  if [ "$rc" -ne 0 ]; then
    # gh-2718 rework thread: NOT_FOUND is NOT an API failure. Every
    # non-first tag train of the day probes a release NO producer has
    # lazy-created yet (the train's own binaries/web-spa/windows legs
    # create it ~20-45 min into their builds; the dispatched
    # create_release=true child creates it at attach time) — gh answers
    # rc 1 with a NOT_FOUND message there, exactly like a real API red.
    # Classify by stderr: known NOT_FOUND wordings → rc 3 ("set absent,
    # draft pending" — the adopt-or-dispatch path exists for precisely
    # this shape); anything else → rc 2 (undeterminable, fail-closed).
    if grep -qiE 'could not resolve to a release|not found \(http 404\)|(^|[^a-z])not found' "$err"; then
      rm -f "$err"
      DRAFT="absent"
      ATTACHED=""
      return 3
    fi
    rm -f "$err"
    return 2
  fi
  rm -f "$err"
  # `.isDraft | tostring` — NOT `// empty`: jq's `//` treats a JSON `false`
  # as falsy and would silently drop the PUBLISHED verdict (the gh-2718
  # exact shape!) as undeterminable. tostring keeps true/false/null
  # distinguishable; null (missing key) fails the case below fail-closed.
  draft="$(printf '%s' "$json" | jq -r '.isDraft | tostring' 2>/dev/null)" || return 2
  case "$draft" in
    true | false) DRAFT="$draft" ;;
    *) return 2 ;;
  esac
  ATTACHED="$(printf '%s' "$json" | jq -r '.assets[].name' 2>/dev/null)" || return 2
  return 0
}

# set_missing <tag> <attached-file> <out-file> — write the missing subset
# of the expected set (vs the attached names file) to out-file. Files, not
# pipes, so comm's stdin convention never depends on the platform.
set_missing() {
  local tag="$1" attached="$2" out="$3"
  expected_names "$tag" | sort > "$out"
  comm -13 "$attached" "$out" > "${out}.missing"
}

case "$sub" in
  expected)
    [ "${1:-}" ] || usage
    expected_names "$1"
    exit 0
    ;;

  missing)
    [ -n "${1:-}" ] || usage
    tag="$1"
    probe_rc=0
    probe_release "$tag" || probe_rc=$?
    if [ "$probe_rc" -eq 2 ]; then
      echo "::error::cannot determine the release state of $tag — refusing to judge the macOS app set (fail-closed: an undeterminable probe must never pass)" >&2
      exit 2
    fi
    tmp_missing="$(mktemp)"
    trap 'rm -f "$tmp_missing" "${tmp_missing}.attached" "${tmp_missing}.missing"' EXIT
    # rc 3 (release absent) = the set is absent, the draft is still pending:
    # judge it as a full-set miss, not an API failure.
    printf '%s\n' "$ATTACHED" | sed '/^$/d' | sort > "${tmp_missing}.attached"
    set_missing "$tag" "${tmp_missing}.attached" "$tmp_missing"
    cat "${tmp_missing}.missing"
    [ ! -s "${tmp_missing}.missing" ]
    ;;

  run)
    [ "${1:-}" ] || usage
    tag="$1"
    outfile="${2:-}"
    outcome=""
    write_outcome() {
      if [ -n "$outfile" ]; then
        printf 'outcome=%s\n' "$outcome" > "$outfile"
      else
        printf 'outcome=%s\n' "$outcome"
      fi
    }

    # Initial probe. NOT_FOUND (rc 3) is NOT an API failure: the draft is
    # still pending — nothing has lazy-created it yet on every non-first
    # train of the day — so the flow falls through to the adopt-or-dispatch
    # loop (the dispatched create_release=true child creates the draft at
    # attach time). Only a genuine API failure (rc 2, twice, with a delay
    # between attempts) stays fail-closed missed — never dispatch a ~90-min
    # build on an undeterminable verdict.
    probe_rc=0
    probe_release "$tag" || probe_rc=$?
    if [ "$probe_rc" -eq 2 ]; then
      echo "probe blip — retrying after ${poll}s (gh-172: transient API errors retry, they do not judge)"
      sleep "$poll"
      probe_release "$tag" || probe_rc=$?
    fi
    if [ "$probe_rc" -eq 2 ]; then
      echo "::error::cannot determine the release state of $tag after retries — the macOS app set probe failed (gh-2718 fail-closed: not dispatching a ~90-min build on an undeterminable verdict)" >&2
      outcome="missed"
      write_outcome
      exit 1
    fi

    # Already there: the daily pre-stager won the race — a second build of
    # the same bytes helps nobody (gh-2637 skip-check precedent).
    tmp_run="$(mktemp)"
    trap 'rm -f "$tmp_run" "${tmp_run}.expected" "${tmp_run}.attached" "${tmp_run}.missing"' EXIT
    expected_names "$tag" | sort > "${tmp_run}.expected"
    printf '%s\n' "$ATTACHED" | sed '/^$/d' | sort > "${tmp_run}.attached"
    set_missing "$tag" "${tmp_run}.attached" "$tmp_run"
    if [ ! -s "${tmp_run}.missing" ]; then
      echo "release $tag already carries the macOS app set — macos-app is a no-op (the daily pre-stager won the race)"
      outcome="already-attached"
      write_outcome
      exit 0
    fi

    # PUBLISHED without the set: gh-2042 immutability — nothing can attach
    # post-publish. Never dispatch a ~90-min build for a foregone verdict;
    # the macos-app-gate job owns the loud verdict.
    if [ "$DRAFT" = "false" ]; then
      echo "::warning::release $tag is PUBLISHED without the macOS app set — nothing can attach (gh-2042 AC1: a published release is immutable for fa-* assets); macos-app dispatches no build. The macos-app-gate job judges this release; re-sign remediations of OLD tags legitimately land here." >&2
      outcome="published-immutable"
      write_outcome
      exit 0
    fi

    # Adoption (gh-1903 discipline), correlated by producer tag (gh-2792):
    # while a build-macos run deriving THIS tag is in flight/queued, the
    # single fa-m5 runner is busy with OUR set — adopt-watching it instead
    # of duplicate-dispatching saves ~90-160 min of fa-m5 and one duplicate
    # notarization. A run deriving ANOTHER tag can never deliver this
    # tag's set (gh-2792: the daily pre-stager dispatched on main derives
    # latest-tag+1 — train v1.0.890 watched it build v1.0.891 for 155 of
    # its 200 budgeted minutes) and stops blocking the dispatch the moment
    # it is classified foreign; our child then queues behind it (never
    # cancelled, gh-1903) at the earliest possible queue slot. Undetermined
    # producers (version job still running / log not yet observable) keep
    # a short adopt grace (FA_ADOPT_UNKNOWN_MAX_POLS) so the common
    # first-train shape still adopts; the asset probe remains the verdict.
    # READ-ONLY: nothing here ever cancels a child.
    prod_cache="$(mktemp -d)"
    trap 'rm -rf "$tmp_run" "${tmp_run}.expected" "${tmp_run}.attached" "${tmp_run}.missing" "$prod_cache"' EXIT

    # Judge the current probe state: rc 0 (release exists) and rc 3
    # (release absent — set absent, draft pending) both allow a set
    # verdict; rc 2 (API failure) cannot observe and judges nothing.
    judge() {
      printf '%s\n' "$ATTACHED" | sed '/^$/d' | sort > "${tmp_run}.attached"
      set_missing "$tag" "${tmp_run}.attached" "$tmp_run"
      if [ ! -s "${tmp_run}.missing" ]; then
        echo "macOS app set landed (poll $i) — no dispatch needed"
        outcome="attached"
        write_outcome
        return 0
      fi
      if [ "$DRAFT" = "false" ]; then
        echo "::warning::release $tag was PUBLISHED without the macOS app set — the window closed (gh-2042); the gate judges" >&2
        outcome="published-immutable"
        write_outcome
        return 0
      fi
      return 1
    }

    i=0
    while [ "$i" -lt "$max_polls" ]; do
      i=$((i + 1))
      probe_rc=0
      probe_release "$tag" || probe_rc=$?
      if [ "$probe_rc" -eq 2 ]; then
        echo "probe blip (poll $i) — cannot observe, cannot judge (gh-172); the wait continues"
      else
        if judge; then
          exit 0
        fi
      fi
      ours=0
      undecided=0
      foreign=0
      for run in $(pending_runs); do
        cls="$(producer_class "$run" "$prod_cache" "$tag")" || cls="undetermined"
        case "$cls" in
          ours)
            ours=$((ours + 1))
            ;;
          foreign)
            foreign=$((foreign + 1))
            ;;
          *)
            n="$(cat "$prod_cache/$run.unknown" 2>/dev/null || echo 0)"
            n=$((n + 1))
            printf '%s\n' "$n" > "$prod_cache/$run.unknown"
            if [ "$n" -gt "$adopt_unknown_max" ]; then
              foreign=$((foreign + 1))
            else
              undecided=$((undecided + 1))
            fi
            ;;
        esac
      done
      if [ "$ours" -eq 0 ] && [ "$undecided" -eq 0 ]; then
        echo "no adoptable build-macos producer for $tag (poll $i; ours=$ours undecided=$undecided foreign=$foreign) — dispatching our own producer (gh-2792: a producer deriving another tag can never deliver this tag's set; read-only, no cancel — gh-1903)"
        break
      fi
      echo "waiting for the in-flight build-macos run(s) (poll $i; ours=$ours undecided=$undecided foreign=$foreign) — read-only adopt-watch, no cancel (gh-1903)"
      sleep "$poll"
    done
    if [ "$i" -ge "$max_polls" ]; then
      echo "::error::macos-app poll budget exhausted ($max_polls polls) without the macOS app set — the in-flight producer never delivered (gh-2718)" >&2
      outcome="missed"
      write_outcome
      exit 1
    fi

    # Dispatch OUR producer pinned to THIS tag — the child's release-macos
    # leg attaches through the gh-2042 gate onto the still-draft release
    # (create_release=true: draft-first, publish stays provenance-owned).
    # The watcher (dispatch_and_watch.sh) is read-only (gh-1903): bounds
    # are the child's per-job server-side timeouts and THIS job's
    # timeout-minutes; on leg timeout it orphan-cancels only a
    # never-started child.
    echo "dispatching $child_workflow (version=$tag create_release=true) — watcher: $watcher"
    rc=0
    bash "$watcher" "$child_workflow" \
      --repo "$repo" --ref "$tag" \
      --title "$child_title" \
      -f version="$tag" \
      -f create_release=true \
      -f sha="${GITHUB_SHA:-}" || rc=$?
    if [ "$rc" -ne 0 ]; then
      echo "::error::$child_workflow (our macOS app producer for $tag) failed or never appeared (rc $rc) — the set cannot land inside this train's window" >&2
      outcome="missed"
      write_outcome
      exit 1
    fi

    # Final wait: the child completed — its attach is clobber-idempotent
    # and gate-guarded; poll briefly for the probe to observe it.
    i=0
    while [ "$i" -lt "$max_polls" ]; do
      i=$((i + 1))
      probe_rc=0
      probe_release "$tag" || probe_rc=$?
      if [ "$probe_rc" -eq 2 ]; then
        echo "probe blip (poll $i) — cannot observe, cannot judge (gh-172); the wait continues"
      elif judge; then
        exit 0
      fi
      sleep "$poll"
    done
    echo "::error::the producer completed but the macOS app set never landed on $tag (probe exhausted $max_polls polls)" >&2
    outcome="missed"
    write_outcome
    exit 1
    ;;

  post-publish-gate)
    [ -n "${1:-}" ] || usage
    tag="$1"
    shift
    [ "${1:-}" = --waited-outcome ] || usage
    waited="${2:-}"
    probe_rc=0
    probe_release "$tag" || probe_rc=$?
    if [ "$probe_rc" -eq 2 ]; then
      echo "::error::macos-app-gate: cannot determine the release state of $tag — failing CLOSED (gh-2718: an undeterminable probe must never pass the macOS completeness gate)" >&2
      exit 1
    fi
    if [ "$probe_rc" -eq 3 ]; then
      echo "::error::macos-app-gate: release $tag does not exist — failing CLOSED (gh-2718: this gate runs only after release-provenance succeeded, i.e. the release was just published; a missing release object means the publish or the probe lied)" >&2
      exit 1
    fi
    # Verdict semantics (rework advisory, documented): the
    # published-immutable PASS below also covers a manually published draft
    # that lacks the set on the `release`-event arm — accepted, that is the
    # old-tag re-sign remediation contract (gh-2042: nothing can attach to
    # a published release; the next train re-ships). A miss owned by THIS
    # train (waited-outcome missed/unknown/attached-contradiction) reds.
    tmp_gate="$(mktemp)"
    trap 'rm -f "$tmp_gate" "${tmp_gate}.attached" "${tmp_gate}.missing"' EXIT
    printf '%s\n' "$ATTACHED" | sed '/^$/d' | sort > "${tmp_gate}.attached"
    set_missing "$tag" "${tmp_gate}.attached" "$tmp_gate"
    missing="$(cat "${tmp_gate}.missing")"
    if [ -z "$missing" ]; then
      echo "macOS app set complete on release $tag — the desktop app, its no-sandbox twins and the latest-mac.yml update feed are live (gh-2718)"
      exit 0
    fi
    if [ "$waited" = "published-immutable" ]; then
      echo "::warning::release $tag is PUBLISHED without the macOS app set, and this run never owned its draft window (waited-outcome=published-immutable — an old tag's re-sign remediation): not this train's miss, gate passes" >&2
      exit 0
    fi
    {
      echo "::error::macos-app-gate: release $tag is PUBLISHED without the macOS app set — missing [$(printf '%s' "$missing" | tr '\n' ' ')] (gh-2718: waited-outcome=${waited:-<unknown>}). A published release is IMMUTABLE for fa-* assets (gh-2042 AC1): nothing can attach post-publish and its signed SHA256SUMS must not drift. Remediation: the next tag train re-ships the set via its macos-app wait (adopt-or-dispatch); the DMGs of THIS release live on as run artifacts only. Never hand-attach to the published release."
    } >&2
    exit 1
    ;;

  *)
    usage
    ;;
esac
