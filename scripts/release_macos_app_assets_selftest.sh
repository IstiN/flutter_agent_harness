#!/usr/bin/env bash
# Copyright (c) 2026, the Flutter Agent Harness authors.
# Use of this source code is governed by a MIT license that can be found
# in the LICENSE file.
#
# release_macos_app_assets_selftest.sh — fixture self-test for the gh-2718
# macOS app set contract (scripts/release_macos_app_assets.sh, the ci.yml
# macos-app + macos-app-gate jobs).
#
# The gh-2718 incident: the daily build-macos pre-stager loses the publish
# race every day — the tag train's release-provenance publishes the draft
# ~1 h in, the fa-m5 mac leg attaches ~90 min in, the gh-2042 immutability
# gate refuses the late fa-* attach and RELEASE_GATE_PUBLISHED_SKIP=1
# (gh-2050) turns the refusal into a GREEN skip: the release ships Windows
# only, every day. The fix: the train WAITS (bounded) for the mac set via
# the macos-app job (adopt-or-dispatch, gh-2637 precedent) before it signs +
# publishes, and macos-app-gate reds the train when the published release
# still lacks the set — never a green skip that ships nothing.
#
# Proves, on a PATH-stubbed gh (no network, no token):
#   AC1  expected <tag> prints EXACTLY the 13-asset set release-macos
#        attaches today (4 versioned DMGs + 4 versioned auto-update zips +
#        latest-mac.yml + 4 stable-named copies, per the gh-2050 skip
#        warning's asset list) — version-suffixed names derive from the
#        tag, stable names stay version-free;
#   AC2  missing <tag>: rc 1 + one line per missing name on a draft
#        (full-set miss and single-name miss), rc 0 when the set is
#        complete — extra non-mac assets (fa-extension.zip, SHA256SUMS)
#        never count against the set;
#   AC3  fail-closed probing: a red gh API answers rc 2 — the gate treats
#        undeterminable as RED, never as pass;
#   AC4  run <tag> outcome contract (the macos-app job body):
#          draft + set present     → already-attached, rc 0, no dispatch
#          PUBLISHED + set missing → published-immutable, rc 0, no
#                                    dispatch (gh-2042: nothing this job
#                                    can do; the gate judges)
#          draft + set missing, no in-flight build-macos run → dispatch
#                                    build-macos.yml pinned to THIS tag
#                                    (-f version=<tag> -f create_release=true,
#                                    exact displayTitle) → attached, rc 0
#          watcher failure         → missed, rc 1
#          in-flight run drains without attaching → adopt-wait first,
#                                    dispatch only after, → attached
#          set lands while a run is still in flight → attached with NO
#                                    dispatch (the daily pre-stager won)
#   AC5  the outcome file carries EXACTLY one `outcome=<o>` line (the
#        step's GITHUB_OUTPUT contract);
#   AC6  post-publish-gate <tag> --waited-outcome <o>: set present → pass;
#        set missing + published-immutable → pass (an old tag's re-sign
#        remediation is not this run's miss); set missing + missed/empty/
#        attached → ::error:: RED rc 1 with the remediation pointer (a
#        published release is immutable for fa-* — next train re-ships);
#        API failure → RED (fail-closed).
# Same discipline as release_dedupe_selftest.sh (gh-1625).
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="$HERE/release_macos_app_assets.sh"
TMP="$(mktemp -d)"
KEEP_TMP="${KEEP_TMP:-}"
if [ -n "$KEEP_TMP" ]; then
  trap 'echo "KEEP_TMP=$TMP"' EXIT
else
  trap 'rm -rf "$TMP"' EXIT
fi

fails=0
check() { # check <desc> <condition-exit-code: 0 = pass>
  if [ "$2" = "0" ]; then
    echo "  ok: $1"
  else
    echo "  FAIL: $1"
    fails=$((fails + 1))
  fi
}

# ── stub gh (records every call to GH_DISPATCH_LOG, serves the fixtures) ──
#   gh release view … --json isDraft,assets --jq '<projection>'
#       → GH_RELEASE_JSON, the RAW API shape — the REAL script's jq does the
#         projection, so a script regression redden THIS test, not the next
#         release. GH_FLIP_FILE, when non-empty, re-points the served
#         fixture (the fake watcher's "child attached during the wait").
#  gh run list … --status in_progress|queued … --jq '<id projection>'
#      → GH_RUNS_INPROGRESS / GH_RUNS_QUEUED counts (legacy adoption
#        scenarios), served as stable synthesized run IDs 9001+ so the
#        producer classification sees a real candidate; GH_DRAIN_<NAME> =
#        the run-list call ordinal after which the count drains to 0
#        (adoption scenarios); GH_RUNS_IDS_<NAME> (newline-separated)
#        replaces the synthesized IDs for gh-2792 classification
#        scenarios. Each run-list call bumps GH_POLL_COUNT_FILE.
#  gh run view <id> --json jobs         (producer classification)
#      → GH_JOBS_DIR/<id>.jobs when present (the PROJECTED "Derive
#        version" row "<jobId>|<status>|<conclusion-or->"; conclusion
#        null projects to "-"), else a synthetic in-progress job row
#        "Derive version" job (databaseId <id>7, in_progress) — the
#        legacy scenario shape: a live producer whose tag cannot be
#        derived yet without the log.
#  gh run view <id> --job <job> --log   (producer classification)
#      → GH_LOGS_DIR/<id>.log when present (keyed by the RUN id), or
#        GH_LOGS_DIR/<id>.absent → rc 1 (log not yet observable); the
#        synthetic default prints "Using manual version:
#        $GH_SYNTH_TAG" — the legacy scenarios' daily pre-stager is
#        building OUR tag.
#  anything else → exit 1 (unexpected call = test bug, loud).
mkdir -p "$TMP/bin"
cat > "$TMP/bin/gh" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "${GH_DISPATCH_LOG:?GH_DISPATCH_LOG required}"
if [ -n "${GH_STUB_FAIL:-}" ]; then
  echo "gh: The deployment API is experiencing problems (stub)" >&2
  exit 1
fi
if printf '%s' "$*" | grep -qF 'release view'; then
  # Two mid-test "the attach landed" mechanisms (they take PRECEDENCE over
  # GH_RELEASE_ABSENT: once the dispatched child attaches, the release
  # exists):
  #   GH_FLIP_FILE non-empty  → the fake watcher wrote the full-set fixture
  #                             (the DISPATCHED child attached mid-wait);
  #   GH_FLIP_AFTER=<N>       → after <N> run-list polls the set "lands"
  #                             with no watcher involved (the daily
  #                             pre-stager wins while we adopt-watch).
  serve="$GH_RELEASE_JSON"
  if [ -n "${GH_FLIP_FILE:-}" ] && [ -s "$GH_FLIP_FILE" ]; then
    serve="$(cat "$GH_FLIP_FILE")"
  fi
  if [ -n "${GH_FLIP_AFTER:-}" ] && [ -n "${GH_POLL_COUNT_FILE:-}" ] \
      && [ -f "$GH_POLL_COUNT_FILE" ] \
      && [ "$(cat "$GH_POLL_COUNT_FILE" 2>/dev/null || echo 0)" -ge "$GH_FLIP_AFTER" ]; then
    serve="${GH_RELEASE_JSON_FULL:?}"
  fi
  # GH_RELEASE_ABSENT=1: NO release exists yet — gh's real NOT_FOUND answer
  # (GraphQL wording, rc 1). Served ONLY while no flip landed; distinct
  # from GH_STUB_FAIL (a red API above): exactly the distinction the
  # gh-2718 rework thread demands the script under test make (every
  # non-first train of the day probes a tag whose draft no producer has
  # created yet).
  if [ -z "$serve" ]; then
    if [ -n "${GH_RELEASE_ABSENT:-}" ]; then
      echo "gh: Could not resolve to a Release with tagName '$3'." >&2
    fi
    exit 1
  fi
  cat "$serve"
  exit 0
fi
if printf '%s' "$*" | grep -qF 'run list'; then
  n=0
  if [ -n "${GH_POLL_COUNT_FILE:-}" ]; then
    n=$(cat "$GH_POLL_COUNT_FILE" 2>/dev/null || echo 0)
    printf '%s' "$((n + 1))" > "$GH_POLL_COUNT_FILE"
  fi
  if printf '%s' "$*" | grep -qF 'in_progress'; then
    arm=INPROGRESS
  else
    arm=QUEUED
  fi
  eval "count=\${GH_RUNS_${arm}:-0}"
  eval "drain=\${GH_DRAIN_${arm}:-0}"
  if [ "$drain" -gt 0 ] && [ "$n" -ge "$drain" ]; then
    count=0
  fi
  # gh-2792: the classification script consumes run IDs, not counts.
  # GH_RUNS_IDS_<NAME> serves exact per-scenario candidates; the legacy
  # count fixtures synthesize stable IDs (9001+ — a count's identity
  # never changes mid-scenario, so producer_class caching stays sound).
  eval "ids=\${GH_RUNS_IDS_${arm}:-}"
  if [ -n "$ids" ]; then
    printf '%s\n' "$ids"
  else
    i=1
    while [ "$i" -le "$count" ]; do
      printf '900%02d\n' "$i"
      i=$((i + 1))
    done
  fi
  exit 0
fi
if [ "${1:-}" = "run" ] && [ "${2:-}" = "view" ]; then
  # Producer-classification arms (gh-2792): the run's "Derive version"
  # job list and that job's log — the only places the derived tag is
  # observable from another run. (gh run view <id> … → $1="run",
  # $2="view", $3=<run id>.)
  run_id="${3:-}"
  if printf '%s' "$*" | grep -qF -- '--json jobs'; then
    # The stub IS the jq emulator (same discipline as the run-list arm):
    # the fixture carries the PROJECTED row the script's --jq asks for —
    # "<jobId>|<status>|<conclusion-or-->" — the classification contract.
    if [ -n "${GH_JOBS_DIR:-}" ] && [ -f "$GH_JOBS_DIR/$run_id.jobs" ]; then
      cat "$GH_JOBS_DIR/$run_id.jobs"
    else
      printf '%s7|in_progress|-\n' "$run_id"
    fi
    exit 0
  fi
  if printf '%s' "$*" | grep -qF -- '--job'; then
    if [ -n "${GH_LOGS_DIR:-}" ] && [ -f "$GH_LOGS_DIR/$run_id.log" ]; then
      cat "$GH_LOGS_DIR/$run_id.log"
      exit 0
    fi
    if [ -n "${GH_LOGS_DIR:-}" ] && [ -f "$GH_LOGS_DIR/$run_id.absent" ]; then
      echo "gh: log for job of run $run_id not yet available (stub)" >&2
      exit 1
    fi
    # Synthetic default: the daily pre-stager building OUR tag
    # (the legacy adoption scenarios' shape).
    printf 'Derive version\tUNKNOWN STEP\t2026-12-17T00:00:00.000Z Using manual version: %s\n' "${GH_SYNTH_TAG:-}"
    exit 0
  fi
fi
fi
echo "unexpected gh call: $*" >&2
exit 1
STUB
chmod +x "$TMP/bin/gh"

# Fake watcher (FA_DISPATCH_WATCHER shim): records the dispatch argv to
# GH_DISPATCH_LOG, optionally flips the release fixture (the child's attach
# landing during the parent wait), exits GH_WATCHER_RC.
cat > "$TMP/bin/fake-watcher.sh" <<'WATCHER'
#!/usr/bin/env bash
echo "watcher: $*" >> "${GH_DISPATCH_LOG:?GH_DISPATCH_LOG required}"
if [ "${GH_WATCHER_FLIP:-}" = "1" ] && [ -n "${GH_FLIP_FILE:-}" ]; then
  printf '%s\n' "${GH_RELEASE_JSON_FULL:?}" > "$GH_FLIP_FILE"
fi
exit "${GH_WATCHER_RC:-0}"
WATCHER
chmod +x "$TMP/bin/fake-watcher.sh"

TAG=v1.0.862
V=1.0.862

release_fixture() { # release_fixture <isDraft> <name>... — writes the RAW
  # gh release view --json isDraft,assets shape to a UNIQUE file (fixtures
  # must never clobber each other — GH_RELEASE_JSON_FULL is captured early
  # and must keep serving the full set for every later case), prints path
  local draft="$1"
  shift
  local f
  f="$(mktemp "$TMP/release.XXXXXX")"
  {
    printf '{"isDraft":%s,"assets":[' "$draft"
    local sep="" n
    for n in "$@"; do
      printf '%s{"name":"%s"}' "$sep" "$n"
      sep=', '
    done
    printf ']}'
  } > "$f"
  printf '%s' "$f"
}

full_names() {
  cat <<EOF
fa-macos-arm64-$V.dmg
fa-macos-x86_64-$V.dmg
fa-macos-nosandbox-arm64-$V.dmg
fa-macos-nosandbox-x86_64-$V.dmg
fa-macos-arm64-$V-mac.zip
fa-macos-x86_64-$V-mac.zip
fa-macos-nosandbox-arm64-$V-mac.zip
fa-macos-nosandbox-x86_64-$V-mac.zip
fa-macos-arm64-mac.zip
fa-macos-x64-mac.zip
fa-nosandbox-macos-arm64.dmg
fa-nosandbox-macos-x86_64.dmg
latest-mac.yml
EOF
}

export GH_RELEASE_JSON_FULL="$(release_fixture true $(full_names))"

run_sub() { # run_sub <case> <script args...> — the REAL script against the
  # stub; output → $TMP/stdout.<case>, argv log → $TMP/calls.log, rc → $RC
  local case="$1"
  shift
  mkdir -p "$TMP/jobs" "$TMP/logs"
  : > "$TMP/calls.log"
  : > "$TMP/stdout.$case"
  : > "$TMP/poll_n"
  rm -f "$TMP/flip"
  GH_DISPATCH_LOG="$TMP/calls.log" \
    GH_POLL_COUNT_FILE="$TMP/poll_n" \
    GH_FLIP_FILE="$TMP/flip" \
    GH_JOBS_DIR="${GH_JOBS_DIR:-$TMP/jobs}" \
    GH_LOGS_DIR="${GH_LOGS_DIR:-$TMP/logs}" \
    GH_SYNTH_TAG="${GH_SYNTH_TAG:-$TAG}" \
    GITHUB_REPOSITORY="IstiN/flutter_agent_harness" \
    PATH="$TMP/bin:$PATH" \
    FA_DISPATCH_WATCHER="$TMP/bin/fake-watcher.sh" \
    FA_POLL_SECONDS=0 \
    FA_MAX_POLLS=40 \
    bash "$SCRIPT" "$@" >"$TMP/stdout.$case" 2>&1
  RC=$?
}

has_line() { # has_line <file> <fixed line>
  grep -qxF -- "$2" "$1"
}

# ── AC1: expected names ───────────────────────────────────────────────────
echo "AC1 expected <tag> — the exact 13-asset set"
run_sub exp1 expected "$TAG"
check "expected exits 0" "$([ "$RC" -eq 0 ] && echo 0 || echo 1)"
check "expected lists exactly 13 names" \
  "$([ "$(grep -c . "$TMP/stdout.exp1")" -eq 13 ] && echo 0 || echo 1)"
check "expected carries the version-suffixed DMGs" \
  "$((has_line "$TMP/stdout.exp1" "fa-macos-arm64-$V.dmg" && \
      has_line "$TMP/stdout.exp1" "fa-macos-x86_64-$V.dmg") && echo 0 || echo 1)"
check "expected carries the version-suffixed no-sandbox DMG twins" \
  "$((has_line "$TMP/stdout.exp1" "fa-macos-nosandbox-arm64-$V.dmg" && \
      has_line "$TMP/stdout.exp1" "fa-macos-nosandbox-x86_64-$V.dmg") && echo 0 || echo 1)"
check "expected carries the version-suffixed auto-update zips" \
  "$((has_line "$TMP/stdout.exp1" "fa-macos-arm64-$V-mac.zip" && \
      has_line "$TMP/stdout.exp1" "fa-macos-x86_64-$V-mac.zip" && \
      has_line "$TMP/stdout.exp1" "fa-macos-nosandbox-arm64-$V-mac.zip" && \
      has_line "$TMP/stdout.exp1" "fa-macos-nosandbox-x86_64-$V-mac.zip") && echo 0 || echo 1)"
check "expected carries the version-free stable copies" \
  "$((has_line "$TMP/stdout.exp1" "fa-macos-arm64-mac.zip" && \
      has_line "$TMP/stdout.exp1" "fa-macos-x64-mac.zip" && \
      has_line "$TMP/stdout.exp1" "fa-nosandbox-macos-arm64.dmg" && \
      has_line "$TMP/stdout.exp1" "fa-nosandbox-macos-x86_64.dmg") && echo 0 || echo 1)"
check "expected carries latest-mac.yml" \
  "$((has_line "$TMP/stdout.exp1" "latest-mac.yml") && echo 0 || echo 1)"

# ── AC2: missing detection ────────────────────────────────────────────────
echo "AC2 missing <tag> — draft probe"
export GH_RELEASE_JSON="$(release_fixture true)" # zero assets
run_sub miss_all missing "$TAG"
check "full-set miss exits 1" "$([ "$RC" -eq 1 ] && echo 0 || echo 1)"
check "full-set miss lists all 13 names" \
  "$([ "$(grep -c . "$TMP/stdout.miss_all")" -eq 13 ] && echo 0 || echo 1)"

export GH_RELEASE_JSON="$(release_fixture true $(full_names | grep -v '^latest-mac.yml$'))"
run_sub miss_one missing "$TAG"
check "single-name miss exits 1" "$([ "$RC" -eq 1 ] && echo 0 || echo 1)"
check "single-name miss names ONLY latest-mac.yml" \
  "$([ "$(grep -c . "$TMP/stdout.miss_one")" -eq 1 ] && \
     has_line "$TMP/stdout.miss_one" 'latest-mac.yml' && echo 0 || echo 1)"

export GH_RELEASE_JSON="$GH_RELEASE_JSON_FULL"
run_sub miss_none missing "$TAG"
check "complete set exits 0" "$([ "$RC" -eq 0 ] && echo 0 || echo 1)"
check "complete set prints nothing" "$([ ! -s "$TMP/stdout.miss_none" ] && echo 0 || echo 1)"

export GH_RELEASE_JSON="$(release_fixture true $(full_names) fa-extension.zip SHA256SUMS fa-setup-windows-x64.exe)"
run_sub miss_extra missing "$TAG"
check "extra non-mac assets never count against the set (rc 0)" \
  "$([ "$RC" -eq 0 ] && echo 0 || echo 1)"

# ── AC3: fail-closed probing ──────────────────────────────────────────────
echo "AC3 red API — fail-closed"
GH_RELEASE_JSON="$GH_RELEASE_JSON_FULL" GH_STUB_FAIL=1 \
  run_sub api_fail missing "$TAG"
check "red API probe exits 2 (undeterminable)" "$([ "$RC" -eq 2 ] && echo 0 || echo 1)"

# ── AC3b: release NOT_FOUND ≠ API failure (gh-2718 rework thread) ─────────
# Every non-first train of the day probes a tag whose draft no producer has
# created yet (the train's own binaries/web-spa/windows legs lazy-create it
# ~20-45 min in; auto_release.sh creates nothing at tag-push time). The
# initial probe MUST read NOT_FOUND as "set absent, draft pending" and fall
# through to the adopt-or-dispatch loop — the dispatched create_release=true
# child creates the missing draft itself. A persistent red API stays
# fail-closed (missed).
echo "AC3b release absent — draft pending, never conflated with API failure"

GH_RELEASE_JSON= GH_RELEASE_ABSENT=1 GH_WATCHER_FLIP=1 \
  run_sub nf_dispatch run "$TAG" "$TMP/out.nf_dispatch"
check "not-found + no in-flight run → dispatch, exits 0" "$([ "$RC" -eq 0 ] && echo 0 || echo 1)"
check "not-found dispatch reports outcome=attached" \
  "$((has_line "$TMP/out.nf_dispatch" "outcome=attached") && echo 0 || echo 1)"
check "not-found dispatch pinned THIS tag" \
  "$(grep -qF -- '-f version=v1.0.862' "$TMP/calls.log" && echo 0 || echo 1)"
check "not-found never reds with the undeterminable error" \
  "$(! grep -qF 'cannot determine the release state' "$TMP/stdout.nf_dispatch" && echo 0 || echo 1)"

GH_RELEASE_JSON= GH_RELEASE_ABSENT=1 \
  GH_RUNS_INPROGRESS=1 GH_DRAIN_INPROGRESS=2 GH_WATCHER_FLIP=1 \
  run_sub nf_adopt run "$TAG" "$TMP/out.nf_adopt"
check "not-found + in-flight run → adopt-wait first, then dispatch, rc 0" \
  "$([ "$RC" -eq 0 ] && echo 0 || echo 1)"
check "not-found adopt ends outcome=attached" \
  "$((has_line "$TMP/out.nf_adopt" "outcome=attached") && echo 0 || echo 1)"
check "not-found adopt logged the read-only wait" \
  "$(grep -qF 'in-flight build-macos run' "$TMP/stdout.nf_adopt" && echo 0 || echo 1)"

GH_RELEASE_JSON= GH_RELEASE_ABSENT=1 GH_STUB_FAIL=1 \
  run_sub nf_api run "$TAG" "$TMP/out.nf_api"
check "genuine red API on an absent release stays fail-closed (missed)" \
  "$([ "$RC" -eq 1 ] && echo 0 || echo 1)"
check "fail-closed path still reports outcome=missed" \
  "$((has_line "$TMP/out.nf_api" "outcome=missed") && echo 0 || echo 1)"

GH_RELEASE_JSON= GH_RELEASE_ABSENT=1 GH_STUB_FAIL= \
  run_sub nf_missing missing "$TAG"
check "not-found on the missing probe = set absent (rc 1, all 13 names)" \
  "$([ "$RC" -eq 1 ] && [ "$(grep -c . "$TMP/stdout.nf_missing")" -eq 13 ] && echo 0 || echo 1)"

GH_RELEASE_JSON= GH_RELEASE_ABSENT=1 GH_STUB_FAIL= \
  run_sub nf_gate post-publish-gate "$TAG" --waited-outcome attached
check "gate on a NOT-FOUND release → RED (post-provenance the release must exist)" \
  "$([ "$RC" -eq 1 ] && echo 0 || echo 1)"

GH_RELEASE_JSON= GH_RELEASE_ABSENT=1 GH_STUB_FAIL= \
  run_sub nf_gate_imm post-publish-gate "$TAG" --waited-outcome published-immutable
check "gate must NOT pass published-immutable on a nonexistent release" \
  "$([ "$RC" -eq 1 ] && echo 0 || echo 1)"

# ── AC4: run outcomes ─────────────────────────────────────────────────────
echo "AC4 run <tag> — the macos-app job body"

# draft + full set → already-attached, no dispatch
GH_RELEASE_JSON="$GH_RELEASE_JSON_FULL" GH_WATCHER_FLIP= \
  run_sub run_attached run "$TAG" "$TMP/out.run_attached"
check "already-attached exits 0" "$([ "$RC" -eq 0 ] && echo 0 || echo 1)"
check "already-attached reports outcome=already-attached" \
  "$((has_line "$TMP/out.run_attached" "outcome=already-attached") && echo 0 || echo 1)"
check "already-attached dispatches nothing" \
  "$(! grep -q '^watcher: ' "$TMP/calls.log" && echo 0 || echo 1)"

# published + missing → published-immutable, no dispatch
GH_RELEASE_JSON="$(release_fixture false)" GH_WATCHER_FLIP= \
  run_sub run_published run "$TAG" "$TMP/out.run_published"
check "published-immutable exits 0 (the bounded window closed; the gate judges)" \
  "$([ "$RC" -eq 0 ] && echo 0 || echo 1)"
check "published-immutable reports outcome=published-immutable" \
  "$((has_line "$TMP/out.run_published" "outcome=published-immutable") && echo 0 || echo 1)"
check "published-immutable dispatches nothing" \
  "$(! grep -q '^watcher: ' "$TMP/calls.log" && echo 0 || echo 1)"

# draft + missing + no in-flight run → dispatch THIS tag → attached
GH_RELEASE_JSON="$(release_fixture true)" GH_WATCHER_FLIP=1 \
  run_sub run_dispatch run "$TAG" "$TMP/out.run_dispatch"
check "dispatch path exits 0 (child attached during the wait)" "$([ "$RC" -eq 0 ] && echo 0 || echo 1)"
check "dispatch path reports outcome=attached" \
  "$((has_line "$TMP/out.run_dispatch" "outcome=attached") && echo 0 || echo 1)"
check "dispatch pins THIS tag (version=<tag>)" \
  "$(grep -qF -- '-f version=v1.0.862' "$TMP/calls.log" && echo 0 || echo 1)"
check "dispatch passes create_release=true (the child owns the attach)" \
  "$(grep -qF -- '-f create_release=true' "$TMP/calls.log" && echo 0 || echo 1)"
check "dispatch uses the exact displayTitle correlation" \
  "$(grep -qF -- '--title build-macos (create_release=true)' "$TMP/calls.log" && echo 0 || echo 1)"

# watcher failure → missed, rc 1
GH_RELEASE_JSON="$(release_fixture true)" GH_WATCHER_RC=1 GH_WATCHER_FLIP= \
  run_sub run_watcher_fail run "$TAG" "$TMP/out.run_watcher_fail"
check "watcher failure exits 1" "$([ "$RC" -eq 1 ] && echo 0 || echo 1)"
check "watcher failure reports outcome=missed" \
  "$((has_line "$TMP/out.run_watcher_fail" "outcome=missed") && echo 0 || echo 1)"

# in-flight run drains WITHOUT attaching → adopt-wait, then dispatch
GH_RELEASE_JSON="$(release_fixture true)" \
  GH_RUNS_INPROGRESS=1 GH_DRAIN_INPROGRESS=2 GH_WATCHER_FLIP=1 \
  run_sub run_adopt run "$TAG" "$TMP/out.run_adopt"
check "adopt-then-dispatch exits 0" "$([ "$RC" -eq 0 ] && echo 0 || echo 1)"
check "adopt-then-dispatch ends outcome=attached" \
  "$((has_line "$TMP/out.run_adopt" "outcome=attached") && echo 0 || echo 1)"
check "adopt-then-dispatch waited for the in-flight run first" \
  "$(grep -qF 'in-flight build-macos run' "$TMP/stdout.run_adopt" && echo 0 || echo 1)"
check "adopt-then-dispatch dispatched only after the drain" \
  "$(grep -q '^watcher: ' "$TMP/calls.log" && echo 0 || echo 1)"

# set lands while a run is still in flight → attached, NO dispatch
# (GH_FLIP_AFTER=1: after the first adoption poll the daily pre-stager's
# attach lands — no watcher is ever invoked)
GH_RELEASE_JSON="$(release_fixture true)" \
  GH_RUNS_INPROGRESS=1 GH_WATCHER_FLIP= GH_FLIP_AFTER=1 \
  run_sub run_adopt_win run "$TAG" "$TMP/out.run_adopt_win"
check "pre-stager win during adoption exits 0" "$([ "$RC" -eq 0 ] && echo 0 || echo 1)"
check "pre-stager win reports outcome=attached" \
  "$((has_line "$TMP/out.run_adopt_win" "outcome=attached") && echo 0 || echo 1)"
check "pre-stager win dispatches nothing" \
  "$(! grep -q '^watcher: ' "$TMP/calls.log" && echo 0 || echo 1)"

# ── AC7: producer-tag correlation (gh-2792 RED) ──────────────────────────
# The incident: run 4996821771 (train v1.0.890) adopt-watched the daily
# pre-stager (dispatched on main, deriving latest-tag+1 = v1.0.891 — a
# FOREIGN tag) for 155 of its 200 budgeted minutes, then dispatched with a
# remainder no ~160-min fa-m5 child can fit; the job timeout killed the
# wait, the release published without the set, and the gate redded. The
# contract: a producer whose derived tag is not OURS never blocks the
# dispatch — dispatch pinned to THIS tag happens on the FIRST poll.
echo "AC7 foreign producer (gh-2792) — never adopted, dispatch on poll 1"

jobs_fixture() { # jobs_fixture <run-id> <status> <conclusion> — writes the
  # PROJECTED "Derive version" row the classification consumes:
  # "<jobId>|<status>|<conclusion-or-->" (the stub is the jq emulator).
  printf '%s7|%s|%s\n' "$1" "$2" "$3" > "$TMP/jobs/$1.jobs"
}

mkdir -p "$TMP/jobs" "$TMP/logs"
jobs_fixture 77001 completed success
printf 'Derive version\tUNKNOWN STEP\t2026-12-17T05:27:03.2270915Z Previous tag: v1.0.890 → auto-increment to v1.0.999\n' \
  > "$TMP/logs/77001.log"
GH_RELEASE_JSON="$(release_fixture true)" GH_WATCHER_FLIP=1 \
  GH_RUNS_INPROGRESS=0 GH_RUNS_IDS_INPROGRESS="77001" \
  run_sub run_foreign run "$TAG" "$TMP/out.run_foreign"
check "foreign producer → dispatch path exits 0 (the set lands via our child)" \
  "$([ "$RC" -eq 0 ] && echo 0 || echo 1)"
check "foreign producer → outcome=attached" \
  "$((has_line "$TMP/out.run_foreign" "outcome=attached") && echo 0 || echo 1)"
check "foreign producer → ZERO adopt-wait polls (the gh-2792 burn is the bug)" \
  "$(! grep -qF 'in-flight build-macos run' "$TMP/stdout.run_foreign" && echo 0 || echo 1)"
check "foreign producer → dispatch pinned THIS tag" \
  "$(grep -qF -- '-f version=v1.0.862' "$TMP/calls.log" && echo 0 || echo 1)"
check "foreign producer → exactly one watcher dispatch" \
  "$([ "$(grep -c '^watcher: ' "$TMP/calls.log")" -eq 1 ] && echo 0 || echo 1)"

# ── AC8: OURS-producer adoption is preserved (the gh-2718 saving) ─────────
# The daily pre-stager mid-flight for THIS tag (its log derives v1.0.862):
# the adopt-wait must stay — duplicate-building is what gh-2718 exists to
# avoid. No drain, no flip: the watch holds to the poll budget, no
# premature dispatch.
mkdir -p "$TMP/jobs" "$TMP/logs"
jobs_fixture 77002 in_progress -
printf 'Derive version\tUNKNOWN STEP\t2026-12-17T05:27:03.2270915Z Using manual version: v1.0.862\n' \
  > "$TMP/logs/77002.log"
GH_RELEASE_JSON="$(release_fixture true)" GH_WATCHER_FLIP= \
  GH_RUNS_INPROGRESS=0 GH_RUNS_IDS_INPROGRESS="77002" \
  run_sub run_ours run "$TAG" "$TMP/out.run_ours"
check "ours producer → adoption keeps waiting (budget exhausted, no dispatch)" \
  "$([ "$RC" -eq 1 ] && echo 0 || echo 1)"
check "ours producer → outcome=missed" \
  "$((has_line "$TMP/out.run_ours" "outcome=missed") && echo 0 || echo 1)"
check "ours producer → adopt-wait polls happened" \
  "$(grep -qF 'in-flight build-macos run' "$TMP/stdout.run_ours" && echo 0 || echo 1)"
check "ours producer → dispatches nothing (no duplicate build)" \
  "$(! grep -q '^watcher: ' "$TMP/calls.log" && echo 0 || echo 1)"

# ── AC9: undetermined grace — bounded, then dispatch ──────────────────────
# A producer whose version job is still running (log not yet observable)
# keeps the adopt-wait for FA_ADOPT_UNKNOWN_MAX_POLS polls (covers the
# observed ~4 min blobless-checkout derive window) and then dispatches —
# a grace, never a cancel (gh-1903).
mkdir -p "$TMP/jobs" "$TMP/logs"
jobs_fixture 77003 in_progress -
printf 'deriving…\n' > "$TMP/logs/77003.log" # log body without a derive line
GH_RELEASE_JSON="$(release_fixture true)" GH_WATCHER_FLIP=1 \
  GH_RUNS_INPROGRESS=0 GH_RUNS_IDS_INPROGRESS="77003" \
  FA_ADOPT_UNKNOWN_MAX_POLS=2 \
  run_sub run_grace run "$TAG" "$TMP/out.run_grace"
check "undetermined grace → dispatch after the grace window (rc 0)" \
  "$([ "$RC" -eq 0 ] && echo 0 || echo 1)"
check "undetermined grace → outcome=attached" \
  "$((has_line "$TMP/out.run_grace" "outcome=attached") && echo 0 || echo 1)"
check "undetermined grace → exactly FA_ADOPT_UNKNOWN_MAX_POLS adopt-wait polls" \
  "$([ "$(grep -cF 'in-flight build-macos run' "$TMP/stdout.run_grace")" -eq 2 ] && echo 0 || echo 1)"
check "undetermined grace → dispatch pinned THIS tag" \
  "$(grep -qF -- '-f version=v1.0.862' "$TMP/calls.log" && echo 0 || echo 1)"

# ── AC10: dead producer — version job failed → foreign immediately ────────
# A failed version job kills the child before it builds anything: it can
# never deliver a set, so it must not enjoy even the undetermined grace.
mkdir -p "$TMP/jobs" "$TMP/logs"
jobs_fixture 77004 completed failure
GH_RELEASE_JSON="$(release_fixture true)" GH_WATCHER_FLIP=1 \
  GH_RUNS_INPROGRESS=0 GH_RUNS_IDS_INPROGRESS="77004" \
  FA_ADOPT_UNKNOWN_MAX_POLS=99 \
  run_sub run_dead run "$TAG" "$TMP/out.run_dead"
check "dead producer (version job failed) → dispatch on poll 1 despite a 99-poll grace" \
  "$([ "$RC" -eq 0 ] && echo 0 || echo 1)"
check "dead producer → outcome=attached" \
  "$((has_line "$TMP/out.run_dead" "outcome=attached") && echo 0 || echo 1)"
check "dead producer → ZERO adopt-wait polls" \
  "$(! grep -qF 'in-flight build-macos run' "$TMP/stdout.run_dead" && echo 0 || echo 1)"

# ── AC5: outcome file contract ────────────────────────────────────────────
echo "AC5 outcome file contract"
check "outcome file carries EXACTLY one outcome= line" \
  "$([ "$(grep -c '^outcome=' "$TMP/out.run_dispatch")" -eq 1 ] && echo 0 || echo 1)"
check "outcome line is the file's only content" \
  "$([ "$(wc -l < "$TMP/out.run_dispatch")" -eq 1 ] && echo 0 || echo 1)"

# ── AC6: post-publish gate ────────────────────────────────────────────────
echo "AC6 post-publish-gate — loud-red verdicts"

GH_RELEASE_JSON="$GH_RELEASE_JSON_FULL" GH_STUB_FAIL= \
  run_sub gate_present post-publish-gate "$TAG" --waited-outcome attached
check "set present post-publish → pass" "$([ "$RC" -eq 0 ] && echo 0 || echo 1)"

GH_RELEASE_JSON="$(release_fixture false)" GH_STUB_FAIL= \
  run_sub gate_immutable post-publish-gate "$TAG" --waited-outcome published-immutable
check "missing set + published-immutable (old-tag re-sign) → pass" "$([ "$RC" -eq 0 ] && echo 0 || echo 1)"

GH_RELEASE_JSON="$(release_fixture false)" GH_STUB_FAIL= \
  run_sub gate_missed post-publish-gate "$TAG" --waited-outcome missed
check "missing set + missed → RED" "$([ "$RC" -eq 1 ] && echo 0 || echo 1)"
check "RED miss carries the ::error:: annotation" \
  "$(grep -qF '::error::' "$TMP/stdout.gate_missed" && echo 0 || echo 1)"
check "RED miss names the immutability constraint" \
  "$(grep -qiF 'immutable' "$TMP/stdout.gate_missed" && echo 0 || echo 1)"
check "RED miss names the remediation (next train re-ships)" \
  "$(grep -qiF 'Remediation:' "$TMP/stdout.gate_missed" && echo 0 || echo 1)"

GH_RELEASE_JSON="$(release_fixture false)" GH_STUB_FAIL= \
  run_sub gate_unknown post-publish-gate "$TAG" --waited-outcome ''
check "missing set + UNKNOWN outcome (job timeout) → RED (fail-closed)" \
  "$([ "$RC" -eq 1 ] && echo 0 || echo 1)"

GH_RELEASE_JSON="$(release_fixture false)" GH_STUB_FAIL= \
  run_sub gate_contra post-publish-gate "$TAG" --waited-outcome attached
check "missing set + attached (contradiction) → RED" "$([ "$RC" -eq 1 ] && echo 0 || echo 1)"

GH_RELEASE_JSON="$(release_fixture false)" GH_STUB_FAIL=1 \
  run_sub gate_api post-publish-gate "$TAG" --waited-outcome attached
check "red API on the gate probe → RED (fail-closed)" "$([ "$RC" -eq 1 ] && echo 0 || echo 1)"

# ── summary ───────────────────────────────────────────────────────────────
echo
if [ "$fails" -eq 0 ]; then
  echo "PASS: release_macos_app_assets_selftest"
else
  echo "FAIL: release_macos_app_assets_selftest — $fails check(s) red"
fi
exit "$([ "$fails" -eq 0 ] && echo 0 || echo 1)"
