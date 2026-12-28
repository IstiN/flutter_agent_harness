#!/usr/bin/env bash
# Mint a release tag as an ANNOTATED tag pushed with a CI-firing token, and
# verify the tag train actually started (gh-2026). Shared by the two
# draft-capable create paths:
#
#   - scripts/release_attach_or_create.sh (build-macos.yml release-macos,
#     build-mobile.yml release-mobile) — the tag was DEFINITELY missing at
#     attach time;
#   - scripts/release_lazy_draft.sh (build-macos.yml build-macos-cli /
#     build-extension) — a `gh release create` for a missing ref would
#     REST-mint a lightweight API tag with NO push event (the v0.1.408
#     silent class, issue #597): no tag train, a stranded draft.
#
# Why this exists — the v1.0.663 / v1.0.665 stale drafts (gh-2026): the
# release legs pushed the annotated tag through the GH_TOKEN URL, but
# actions/checkout had already persisted the JOB token in the repo-local
# git config as `http.<host>/.extraheader = AUTHORIZATION: basic …`. That
# header outranks the URL-embedded credentials on the wire, so GitHub saw
# a GITHUB_TOKEN push — and GitHub NEVER fires workflow runs for
# GITHUB_TOKEN pushes (gh-1172; docs/ci.md "its token triggers the
# tag-scoped jobs, which GITHUB_TOKEN pushes never do"). Both legs stayed
# green, no tag run ever existed on the refs, the provenance-owned publish
# (gh-1801) never ran, and the daily sweeper deleted the drafts a day
# later. Two guards close the class:
#
#   1. strip the persisted extraheader(s) before the push — the same
#      cleanup the Actions runner's post-job step performs ("Removing HTTP
#      extra header") — so the URL's PAT credentials are what GitHub sees
#      and the push fires ci.yml's `push: tags: ['v*']` train;
#   2. verify the outcome: poll for any workflow run on the tag ref within
#      a bounded budget. A push that triggers nothing fails this script
#      LOUD (no draft is created — the caller never reaches its create
#      step), so the leg goes red with a self-explaining error instead of
#      stranding a draft for the sweeper.
#
# Usage: release_tag_mint.sh <tag>
# Env: GITHUB_REPOSITORY, GITHUB_RUN_ID, GITHUB_JOB, GITHUB_SHA (Actions
#      defaults), GH_TOKEN — a PAT/App token, NEVER the workflow
#      GITHUB_TOKEN (a GITHUB_TOKEN push succeeds but can never trigger
#      the train; static lint pins every call site's export).
#      RELEASE_TARGET_SHA overrides the tag target (defaults GITHUB_SHA).
#      RELEASE_TRAIN_VERIFY_TRIES (default 12) ×
#      RELEASE_TRAIN_VERIFY_SLEEP seconds (default 10) bound the
#      verification; the test harness shrinks both.
set -euo pipefail

tag="${1:?usage: release_tag_mint.sh <tag>}"
repo="${GITHUB_REPOSITORY:?GITHUB_REPOSITORY must be set}"

# Fail fast BEFORE the cryptic crash: the push URL below collapses to ''
# when GH_TOKEN is unset, and git's `fatal: bad repository ''` does not
# point at the env gap (run 39766453580, v1.0.626 mobile leg).
if [ -z "${GH_TOKEN:-}" ]; then
  echo "::error::tag $tag is missing but GH_TOKEN is not set — the annotated-tag push would run 'git push \"\"'. Set GH_TOKEN (PAT/App token) on the calling step, or the tag can never be minted here." >&2
  exit 1
fi

# ── gh-2830 AC4/E5: the mint vector of the duplicate-tag-train class ───────
# This script MINTS A TAG — the same act auto_release.sh performs, so it
# carries the same one-train-per-sha guard: when the newest existing tag
# dereferences to the SAME commit this mint would target and that tag's
# train is RED or IN FLIGHT, the mint would start a duplicate train on an
# already-judged (or already-running) sha. Refuse LOUD before any state
# change (no push, no draft — the caller's leg goes red with the reason).
# A newest tag on an OLDER sha does not block the mint (recovery path —
# the new tag's own train verdicts the new sha). A failing probe fails
# CLOSED: refuse the mint, the next tick re-arms.
if [ -n "${GITHUB_REPOSITORY:-}" ] && command -v gh >/dev/null 2>&1; then
  target_sha="${RELEASE_TARGET_SHA:-${GITHUB_SHA:-}}"
  latest_existing="$(git ls-remote --tags origin 2>/dev/null \
    | sed -n 's#.*refs/tags/\(v[0-9]*\.[0-9]*\.[0-9]*\)$#\1#p' \
    | tr -d v \
    | sort -t. -k1,1n -k2,2n -k3,3n \
    | tail -1)"
  latest_existing="${latest_existing:+v$latest_existing}"
  if [ -n "$latest_existing" ] && [ -n "$target_sha" ]; then
    latest_commit="$(git ls-remote origin "refs/tags/$latest_existing^{}" 2>/dev/null | awk 'NR==1{print $1}' || true)"
    if [ "$latest_commit" = "$target_sha" ]; then
      # Guard-2 capture discipline (gh can exit 0 yet write a warning to
      # stderr — see the block comment at Guard 2): stderr goes to a temp
      # file, NEVER into the captured JSON, and is surfaced only on the
      # failure path. Merging it here would corrupt train_json, fail both
      # jq verdicts into their `|| echo 0` fallbacks, and silently
      # dissolve both refusals (the fail-open PRRT_kwDOTXdlLc7JRcuL
      # pins against).
      train_probe_err="$(mktemp)"
      if ! train_json="$(gh run list --repo "$repo" --branch "$latest_existing" \
          --limit 10 --json status,conclusion,event,databaseId 2>"$train_probe_err")"; then
        echo "::error::gh-2830: refusing to mint $tag — the train-state probe for $latest_existing failed (fail closed): $(cat "$train_probe_err")" >&2
        rm -f "$train_probe_err"
        exit 1
      fi
      rm -f "$train_probe_err"
      mint_in_flight="$(printf '%s' "$train_json" | jq -r '[.[] | select(.status == "queued" or .status == "in_progress")] | length' 2>/dev/null || echo 0)"
      mint_red="$(printf '%s' "$train_json" | jq -r '[.[] | select(.event == "push") | select(.conclusion == "failure" or .conclusion == "cancelled" or .conclusion == "canceled" or .conclusion == "timed_out")] | length' 2>/dev/null || echo 0)"
      if [ "${mint_in_flight:-0}" -gt 0 ]; then
        echo "::error::gh-2830: refusing to mint $tag — the $latest_existing train is IN FLIGHT on the same sha (${target_sha:0:12}); one tag train per sha (AC4/E5). The next tick re-arms after it concludes." >&2
        exit 1
      fi
      # ── gh-2842: the refusal's own prescription, EXECUTED ────────────────
      # A RED same-sha train used to be a terminal refusal: no automation
      # ever ran the "recovery is a rerun of the failed run" the message
      # names, so a quiet main deadlocked every publishing leg at this
      # refusal (gh-2842 + gh-2843 the same day; the v1.0.914 incident —
      # a gh-2718 macos-app-gate red is terminal-by-design for its own
      # train, and its rerun converges GREEN without the wedged producer:
      # macos-app probes the PUBLISHED release → published-immutable →
      # the gate passes). Arm the same recovery the pubdev leg automates
      # (verify_pubdev_release.sh): `gh run rerun --failed` on the newest
      # RED push run — a rerun keeps the original push event, so E5's
      # one-train-per-sha is intact and NOTHING is cancelled (gh-1903) —
      # watch it bounded, then re-judge: green ⇒ the refusal condition
      # dissolved, the mint proceeds; in-flight ⇒ the IN FLIGHT refusal
      # below (the next tick re-arms); still red ⇒ the RED refusal with
      # the recovery outcome recorded. A rejected rerun (permissions, an
      # already-rerunning run, a stub) falls through to the unchanged
      # refusals — fail-closed is never weakened.
      recovery_outcome="not attempted"
      if [ "${mint_red:-0}" -gt 0 ]; then
        failed_run_id="$(printf '%s' "$train_json" | jq -r 'map(select(.event == "push" and (.conclusion == "failure" or .conclusion == "cancelled" or .conclusion == "canceled" or .conclusion == "timed_out"))) | sort_by(-.databaseId) | (.[0].databaseId // empty)' 2>/dev/null || true)"
        if [ -n "$failed_run_id" ]; then
          echo "::notice::gh-2842: the $latest_existing train is RED on the same sha (${target_sha:0:12}) — arming the recovery this refusal prescribes: gh run rerun $failed_run_id --failed (recovery rides the existing train, never a second tag; nothing is cancelled, gh-1903)" >&2
          # The ambient token is RELEASE_PAT at every mint call site —
          # documented for Actions:READ only (docs/ci.md), while a rerun
          # needs Actions:WRITE. Try it first; on rejection fall back to
          # the call site's GITHUB_TOKEN (the mint steps carry it with
          # workflow-level actions:write, e.g. build-mobile.yml) — an API
          # rerun is not a push, so the gh-1172 suppression does not
          # apply. A final rejection names the grant gap — never a shrug.
          rerun_ok=0
          if gh run rerun "$failed_run_id" --repo "$repo" --failed >/dev/null 2>&1; then
            rerun_ok=1
          elif [ -n "${GITHUB_TOKEN:-}" ] && [ "$GITHUB_TOKEN" != "${GH_TOKEN:-}" ]; then
            echo "::notice::gh-2842: the ambient token was rejected for the rerun — falling back to GITHUB_TOKEN (actions:write at the mint call sites)" >&2
            if GH_TOKEN="$GITHUB_TOKEN" gh run rerun "$failed_run_id" --repo "$repo" --failed >/dev/null 2>&1; then
              rerun_ok=1
            fi
          fi
          if [ "$rerun_ok" -eq 1 ]; then
            rec_tries="${RELEASE_TRAIN_RECOVERY_TRIES:-12}"
            rec_sleep="${RELEASE_TRAIN_RECOVERY_SLEEP:-20}"
            recovery_outcome="rerun armed; still inconclusive within the bounded watch"
            for _ in $(seq 1 "$rec_tries"); do
              sleep "$rec_sleep"
              rec_view_err="$(mktemp)"
              if ! rec_json="$(gh run view "$failed_run_id" --repo "$repo" --json status,conclusion 2>"$rec_view_err")"; then
                recovery_outcome="rerun watch probe failed (gh run view): $(head -c 200 "$rec_view_err")"
                rm -f "$rec_view_err"
                break
              fi
              rm -f "$rec_view_err"
              rec_status="$(printf '%s' "$rec_json" | jq -r '.status // empty' 2>/dev/null || true)"
              rec_concl="$(printf '%s' "$rec_json" | jq -r '.conclusion // empty' 2>/dev/null || true)"
              if [ "$rec_status" = "completed" ]; then
                recovery_outcome="rerun concluded ${rec_concl:-unknown}"
                break
              fi
            done
            # Re-probe the train state and recompute both verdicts — the
            # recovery may have flipped it (or armed a rerun that is now
            # in flight). Guard-2 capture discipline here too: a gh
            # exit-0 stderr warning merged into train_json would zero both
            # counts through the `|| echo 0` fallbacks and PASS the mint
            # on a possibly still-red or in-flight train — the exact
            # fail-open PRRT_kwDOTXdlLc7JRcuL pins against.
            train_probe_err="$(mktemp)"
            if ! train_json="$(gh run list --repo "$repo" --branch "$latest_existing" \
                --limit 10 --json status,conclusion,event,databaseId 2>"$train_probe_err")"; then
              echo "::error::gh-2830: refusing to mint $tag — the train-state probe for $latest_existing failed (fail closed): $(cat "$train_probe_err")" >&2
              rm -f "$train_probe_err"
              exit 1
            fi
            rm -f "$train_probe_err"
            mint_in_flight="$(printf '%s' "$train_json" | jq -r '[.[] | select(.status == "queued" or .status == "in_progress")] | length' 2>/dev/null || echo 0)"
            mint_red="$(printf '%s' "$train_json" | jq -r '[.[] | select(.event == "push") | select(.conclusion == "failure" or .conclusion == "cancelled" or .conclusion == "canceled" or .conclusion == "timed_out")] | length' 2>/dev/null || echo 0)"
          else
            recovery_outcome="rerun rejected — the recovery cannot fire without Actions:write on GH_TOKEN (docs/ci.md documents actions:read for the mint PAT); grant the PAT Actions:write or carry GITHUB_TOKEN (actions:write) at the call site"
            echo "::warning::gh-2842: the recovery rerun of $failed_run_id was rejected — RELEASE_PAT-class credentials need Actions:write to rerun; set GITHUB_TOKEN (actions:write) at the mint call site or grant the PAT — continuing to the unchanged refusal" >&2
          fi
        fi
      fi
      if [ "${mint_in_flight:-0}" -gt 0 ]; then
        echo "::error::gh-2830: refusing to mint $tag — the $latest_existing train is IN FLIGHT on the same sha (${target_sha:0:12}) (gh-2842 recovery: $recovery_outcome); one tag train per sha (AC4/E5). The next tick re-arms after it concludes." >&2
        exit 1
      fi
      if [ "${mint_red:-0}" -gt 0 ]; then
        echo "::error::gh-2830: refusing to mint $tag — the $latest_existing train is RED on the same sha (${target_sha:0:12}) (gh-2842 recovery: $recovery_outcome); recovery is a rerun of the failed run, never a second tag (AC4/E5)." >&2
        exit 1
      fi
      if [ "$recovery_outcome" != "not attempted" ] && [ "$recovery_outcome" != "rerun rejected (permissions or an attempt is already running)" ]; then
        echo "::notice::gh-2842: the $latest_existing train recovered on the same sha (${target_sha:0:12}) — gh-2842 recovery: $recovery_outcome; the mint of $tag proceeds" >&2
      fi
    fi
  fi
fi

# Guard 1 — strip the persisted checkout credentials. actions/checkout
# (persist-credentials defaults true) leaves the job token as an
# `http.<host>/.extraheader` in the LOCAL git config; git sends that
# Authorization header on every request to the host, and it outranks the
# URL-embedded GH_TOKEN credentials — the minted push would authenticate
# as GITHUB_TOKEN and the train would never fire (gh-2026). Unset every
# extraheader key the same way the runner's post-job cleanup does.
while IFS= read -r extraheader_key; do
  [ -n "$extraheader_key" ] || continue
  git config --local --unset-all "$extraheader_key" || true
done < <(git config --local --name-only --get-regexp 'http\..*\.extraheader' 2>/dev/null || true)

# Guard 1b — actions/checkout ≥ v7 (gh-2039, run 41393469972) no longer
# writes the job token as a repo-local extraheader key at all: it writes
# a `git-credentials-<uuid>.config` file under RUNNER_TEMP and references
# it from repo-local `includeIf.gitdir:<gitdir>.path` entries. The sweep
# above then no-ops: `--get-regexp` LISTS the key (git resolves it
# through the include) but the key only EXISTS in the included file, so
# the repo-local unset fails silently under `|| true`. Remove every
# include entry pointing at a credentials config file and delete the
# file — exactly what the runner's post-job cleanup does ("Removing
# includeIf entries pointing to credentials config files").
#
# The outer sweep covers the `gitdir:` conditional form, its
# case-insensitive `gitdir/i:` variant, and plain non-conditional
# `include.path` (gh-2039 rework review): a checkout variant writing
# those shapes would otherwise convert "strip + green" into a red
# release leg (Guard 1c still fails the leg closed for any residual
# header, but the strip should have done the job). The inner
# value-scoped `case`/`--unset-all` below guarantees only
# git-credentials-*.config-referencing values are touched, so widening
# the sweep cannot over-strip a benign include.
stripped_v7=0
while IFS= read -r include_key; do
  [ -n "$include_key" ] || continue
  while IFS= read -r include_val; do
    [ -n "$include_val" ] || continue
    case "$include_val" in
      *git-credentials-*.config)
        git config --local --unset-all "$include_key" '.*git-credentials-[^/]*\.config$' || true
        rm -f "$include_val" 2>/dev/null || true
        stripped_v7=1
        ;;
    esac
  done < <(git config --local --get-all "$include_key" 2>/dev/null || true)
done < <(git config --local --name-only --get-regexp 'includeIf\.gitdir(/i)?:|^include\.path$' 2>/dev/null || true)
if [ "$stripped_v7" -eq 1 ]; then
  echo "stripped checkout v7 persisted credentials (includeIf entries + git-credentials config files)"
fi

# Guard 1c — fail loud if an Authorization header STILL resolves for
# github.com after both strips (a scope this script cannot unset: the
# runner user's global/system gitconfig, or a brand-new checkout
# persistence shape). Pushing anyway would authenticate as the
# GITHUB_TOKEN class and strand the release for the sweeper a day later;
# a red leg naming the residual header is the actionable outcome.
residual_header="$(git config --get http.https://github.com/.extraheader 2>/dev/null || true)"
if [ -n "$residual_header" ]; then
  residual_origin="$(git config --show-origin --get http.https://github.com/.extraheader 2>/dev/null | sed 's/\t.*//' | head -n1)"
  echo "::error::a persisted Authorization header still resolves for github.com after the strip (${residual_origin:-unknown origin}) — the minted push would authenticate as the CI-suppressed token and no tag train could fire. Remove it (e.g. git config --global --unset-all http.https://github.com/.extraheader) and re-run." >&2
  exit 1
fi

target="${RELEASE_TARGET_SHA:-${GITHUB_SHA:?}}"
echo "tag $tag missing — minting annotated tag at $target (token-URL push, fires the tag train)"
git fetch origin "$target" --depth=1 2>/dev/null || git fetch origin main --depth=50
# CI checkout carries no identity; annotate as the actions bot without
# touching global config (empty ident → exit 128, run 35426119831).
git -c user.name="github-actions[bot]" \
    -c user.email="41898282+github-actions[bot]@users.noreply.github.com" \
    tag -a "$tag" -m "Release $tag" "$target"
# The push is NOT race-idempotent: tags never fast-forward, and the daily
# flow has up to ~5 parallel minters converging on the same missing tag
# (build-macos-cli's two arch legs plus build-extension and both attach
# legs). The loser's push is rejected ("already exists") — that is a WIN
# (a sibling leg minted the same commit), never a failure. Re-probe the
# ref before failing: present → continue to train verification; still
# absent → the push genuinely failed (credential, perms, incident) and
# the leg must go red with a self-explaining error.
if ! git push "${GH_TOKEN:+https://x-access-token:${GH_TOKEN}@github.com/${repo}.git}" "refs/tags/$tag"; then
  if git ls-remote --exit-code origin "refs/tags/$tag" >/dev/null 2>&1; then
    echo "tag $tag was minted concurrently by a sibling leg — continuing to train verification"
  else
    echo "::error::tag $tag push failed and the ref is still missing — the push itself failed (credential, permissions, or a GitHub incident), not a race with a sibling leg. No draft will be created; fix the push and re-run." >&2
    exit 1
  fi
fi

# Guard 2 — the train must actually start. A push that fires no workflow
# run (a GITHUB_TOKEN-classed credential on the wire, a GitHub incident, a
# workflow-file mismatch at the tag commit) silently strands every draft
# attached to the tag: green legs, no publish, the sweeper cleans up a day
# later (v1.0.663 / v1.0.665). The run row for the push event appears
# within seconds; poll briefly and fail loud.
tries="${RELEASE_TRAIN_VERIFY_TRIES:-12}"
sleep_s="${RELEASE_TRAIN_VERIFY_SLEEP:-10}"
runs_seen=0
for _ in $(seq 1 "$tries"); do
  sleep "$sleep_s"
  # A probe failure must NOT read as "no train": gh prefers GH_TOKEN (the
  # RELEASE_PAT) for this call, so a fine-grained PAT without Actions:read,
  # an expired PAT, or a rate limit all land here. Swallowing the error
  # (2>/dev/null || echo 0) burns the whole budget and then blames the push
  # credential — a misleading RCA on a red release leg. Fail fast and
  # surface the probe's own output instead.
  # gh can exit 0 yet write a warning to stderr (deprecation/upgrade
  # notice, config warning); merging stderr into the captured value would
  # corrupt the numeric check below ("integer expression expected") and
  # read as "no train" — rolling back a possibly-live tag over a benign
  # warning. Keep stderr OUT of the success value; surface it only on the
  # failure path.
  probe_err="$(mktemp)"
  probe_out="$(gh run list --repo "$repo" --branch "$tag" --limit 10 \
    --json databaseId --jq 'length' 2>"$probe_err")" || {
    echo "::error::train verification probe failed for $tag (gh run list): $(cat "$probe_err") — a failing probe (RELEASE_PAT without Actions:read, expired PAT, rate limit) is NOT evidence of a suppressed train; fix the probe credential before re-running." >&2
    rm -f "$probe_err"
    exit 1
  }
  rm -f "$probe_err"
  if [ "${probe_out:-0}" -gt 0 ]; then
    runs_seen=1
    break
  fi
done
if [ "$runs_seen" -ne 1 ]; then
  # Roll the untrained tag back before failing: the pushed ref left in
  # place would make the prescribed "fix the credential and re-run" skip
  # the mint (and its train check) entirely — the caller's plain
  # `gh release create --draft` would then attach a draft to a ref whose
  # train never ran, silently re-arming the exact stranded-draft shape
  # this script exists to prevent (v1.0.663 / v1.0.665). Drop the LOCAL
  # tag object too: a reused self-hosted workspace would otherwise die at
  # `git tag -a` on the re-run.
  echo "::warning::rolling back the untrained tag ref so a fixed re-run can re-mint" >&2
  git push "${GH_TOKEN:+https://x-access-token:${GH_TOKEN}@github.com/${repo}.git}" ":refs/tags/$tag" ||
    echo "::warning::rollback of refs/tags/$tag failed — a re-run will skip the mint (tag exists) and can strand the draft; delete refs/tags/$tag manually before re-running" >&2
  git tag -d "$tag" >/dev/null 2>&1 || true
  echo "::error::tag train did not start for $tag: pushed refs/tags/$tag to ${repo} but no workflow run appeared on the ref within the verification budget — the push likely authenticated as a CI-suppressed token (GitHub never fires workflows for GITHUB_TOKEN pushes; the persisted actions/checkout extraheader must not outrank the GH_TOKEN push credentials), or the tag-trigger filter does not match. No draft was created; fix the push credential and re-run." >&2
  exit 1
fi
echo "✅ tag train for $tag started (workflow run visible on the ref) — the draft publish path is live"
