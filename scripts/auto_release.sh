#!/usr/bin/env bash
# Auto-release (gh-1522): cut the annotated TAG + GitHub Release directly —
# the git tag is the single source of truth for versions and ZERO files are
# mutated in-repo. The retired flow (this script used to patch-bump
# pubspec.yaml / CHANGELOG.md / flutter_app/pubspec.{yaml,lock} and push a
# 'chore(release):' commit straight to protected main) landed a 4-file bot
# commit on main per release: noisy history, a direct-to-main bot push
# path, CHANGELOG growth toward the pub.dev 256 KiB cap (gh-1452), and
# pubspec.lock churn that invalidated flutter_app's --enforce-lockfile
# (gh-1265). Now:
#
#   latest tag + 1  →  `git tag -a v$next origin/main`  →  push the tag
#
# NO GitHub Release is created here (gh-1801): this script has an EMPTY
# resolved asset list, and creating the release would publish an empty
# `latest` that breaks `fa update` until the binaries backfill. The
# tag-run binaries job owns release creation — draft-first, published
# only after an asset upload lands.
#
# Runs in CI on every push to main / the 2h catch-up cron / manual dispatch
# (the `release` job in .github/workflows/ci.yml). The job authenticates via
# actions/create-github-app-token (RELEASE_APP_ID + RELEASE_APP_PRIVATE_KEY);
# the App token pushes the tag because GITHUB_TOKEN pushes never trigger the
# tag-scoped publish/binaries jobs (gh-1172). The App remains the ONLY
# bypass actor on the main ruleset but no longer needs to push to main at
# all — releases never touch the branch.
#
# The tag push fires the ci.yml `publish` job, which stamps the staged
# publish tree from the SAME tag (scripts/stage_publish_package.sh <dir>
# <version>) — the tag↔staged-version invariant is guarded there.
#
# Dry-run: RELEASE_DRY_RUN=1 (or "true") computes the tag that WOULD be
# cut, logs it, and stops before any push.
#
# Release notes: scripts/release_notes.sh is NOT invoked here anymore —
# with no release create there is no body to prepare. The release body is
# owned by the tag-run binaries job's lazy draft create
# (scripts/release_lazy_draft.sh), which folds the curated CHANGELOG
# section via release_notes.sh into the DRAFT it creates; the signed
# provenance job publishes it (gh-1801).
set -euo pipefail

# Tag authorship names the App so releases are attributable in history
# (auditability contract, gh-1172).
git config user.name "fa-release-bot[bot]"
git config user.email "fa-release-bot[bot]@users.noreply.github.com"

dry_run=0
case "${RELEASE_DRY_RUN:-0}" in 1|true|yes) dry_run=1 ;; esac

# Coalescing guards: pub.dev rate-limits publishes (~12/day), so releases are
# capped at one per 2h; runs with nothing new since the last tag are skipped.

# ── gh-2830: one tag train per sha ─────────────────────────────────────────
# (a) Stale-local-tag reconcile. `git fetch origin main --tags` NEVER
#     force-updates an existing local tag, so a stale local v(n)
#     dereferences an older commit and `git rev-list v(n)..origin/main`
#     counts phantom pending commits — re-cutting v(n+1) on the SAME
#     remote sha (the v1.0.908→v1.0.909 duplicate-train class). Reconcile
#     the local last tag against its REMOTE peel before any decision.
#     Local-only; nothing is force-pushed (the no-tag-rewrite invariant
#     is untouched).
# (b) AC4: when the sha is UNCHANGED (pending == 0 — the only "same sha"
#     shape), the last tag's train must be terminal-GREEN before this
#     tick does anything: a RED or IN-FLIGHT train on the same sha means
#     the work is already being (or was) published and a second tag
#     would start a duplicate train. Refuse = exit 0 + loud notice (the
#     tick stays green-neutral; the next tick re-arms after the train
#     concludes). A RED train on an OLDER sha does not block a newer
#     sha's tag — that is the recovery path (the new train's own gate
#     verdicts the new sha). A failing probe fails CLOSED: refuse.
# (a') The reconcile must precede `git fetch origin main --tags`: a
#     DIVERGED local tag makes that fetch fail outright (`! [rejected] …
#     would clobber existing tag`, non-zero exit) and the whole tick
#     dies under set -e before any guard runs.
last_tag=$(git tag --sort=-v:refname | grep -E '^v[0-9]+[.][0-9]+[.][0-9]+$' | head -1 || true)
if [ -n "$last_tag" ]; then
  # Compare TAG OBJECTS (not peeled commits): a stale commit AND a
  # divergent object (same commit, different tag object) both make the
  # plain `--tags` fetch fail with "would clobber existing tag".
  tag_obj_local="$(git rev-parse --verify "refs/tags/$last_tag" 2>/dev/null || true)"
  remote_obj="$(git ls-remote origin "refs/tags/$last_tag" 2>/dev/null | awk 'NR==1{print $1}' || true)"
  if [ -n "$tag_obj_local" ] && [ -n "$remote_obj" ] && [ "$tag_obj_local" != "$remote_obj" ]; then
    tag_sha_local="$(git rev-parse --verify "$last_tag^{commit}" 2>/dev/null || true)"
    remote_peel="$(git ls-remote origin "refs/tags/$last_tag^{}" 2>/dev/null | awk 'NR==1{print $1}' || true)"
    echo "::warning::gh-2830: local $last_tag (${tag_sha_local:0:12}) diverges from the remote tag (${remote_peel:-?}) — reconciling the local tag (a stale local tag counts phantom pending commits, re-cuts a tag on the same sha, and clobbers the fetch)"
    git fetch --force origin "refs/tags/$last_tag:refs/tags/$last_tag" --quiet
  fi
fi

git fetch origin main --tags --quiet

if [ -n "$last_tag" ]; then
  pending=$(git rev-list --count "$last_tag..origin/main")
  if [ "$pending" -eq 0 ]; then
    tag_sha="$(git rev-parse --verify "$last_tag^{commit}" 2>/dev/null || echo "")"
    train_state="unprobed"
    if [ -n "${GITHUB_REPOSITORY:-}" ] && command -v gh >/dev/null 2>&1; then
      if train_json="$(gh run list --repo "$GITHUB_REPOSITORY" --branch "$last_tag" \
          --limit 10 --json status,conclusion,event 2>&1)"; then
        red_train="$(printf '%s' "$train_json" | jq -r '[.[] | select(.event == "push") | select(.conclusion == "failure" or .conclusion == "cancelled" or .conclusion == "canceled" or .conclusion == "timed_out")] | length' 2>/dev/null || echo 0)"
        in_flight="$(printf '%s' "$train_json" | jq -r '[.[] | select(.status == "queued" or .status == "in_progress")] | length' 2>/dev/null || echo 0)"
        if [ "${in_flight:-0}" -gt 0 ]; then
          train_state="in-flight"
        elif [ "${red_train:-0}" -gt 0 ]; then
          train_state="red"
        else
          train_state="green"
        fi
      else
        train_state="probe-error"
      fi
    fi
    case "$train_state" in
      in-flight)
        echo "::notice::gh-2830: refusing to cut a second tag on ${tag_sha:0:12} — the $last_tag train is still IN FLIGHT; one tag train per sha, the next tick re-arms after it concludes (AC4).${RELEASE_DRY_RUN:+ (DRY-RUN: the cut would have been refused)}" >&2
        exit 0
        ;;
      red)
        echo "::notice::gh-2830: refusing to cut a second tag on ${tag_sha:0:12} — the $last_tag train is RED; recovery is a rerun of the failed run (gh-1899 doctrine), never a second tag on the same sha (AC4).${RELEASE_DRY_RUN:+ (DRY-RUN: the cut would have been refused)}" >&2
        exit 0
        ;;
      probe-error)
        echo "::warning::gh-2830: the train-state probe for $last_tag failed — FAIL CLOSED, refusing to cut a tag on ${tag_sha:0:12} ($train_json); the next tick re-arms" >&2
        exit 0
        ;;
      *)
        echo "Auto-release: nothing new since $last_tag, skipping."
        exit 0
        ;;
    esac
  fi
  # The 2h window runs from the RELEASE, not from the commit the tag points
  # at: commits can sit pending on main for hours before the cron/dispatch
  # cuts the tag (the common catch-up path), and reading the commit date
  # would let extra releases through exactly when this guard (and the
  # pub.dev ~12/day rate limit) exists to stop them (PR #1526 thread 5).
  # Annotated tags carry a tagger date; a lightweight tag (never cut by
  # this script, but defensive) falls back to the commit date.
  tag_ts=$(git for-each-ref --format='%(taggerdate:unix)' "refs/tags/$last_tag")
  [ -n "$tag_ts" ] || tag_ts=$(git log -1 --format=%ct "$last_tag")
  tag_age=$(( $(date +%s) - tag_ts ))
  if [ "$tag_age" -lt 7200 ]; then
    echo "Auto-release: coalesced — $last_tag is ${tag_age}s old (<2h); $pending commit(s) pending. Next eligible push or the 2h cron will release them."
    exit 0
  fi
fi

# Tag-push race honesty: a tag that appeared mid-run makes `next` stale —
# the push rejects it (already exists) and the retry loop re-derives from
# the freshly fetched tags. Never blind-push over an existing tag.
for attempt in 1 2 3; do
  git fetch origin main --tags --quiet

  latest_tag=$(git tag --sort=-v:refname | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | head -1 || true)
  if [ -z "$latest_tag" ]; then
    echo "::error::no vX.Y.Z tag found — refusing to invent a first version (cut v0.1.0 manually)." >&2
    exit 1
  fi
  current="${latest_tag#v}"
  IFS='.' read -r major minor patch <<< "$current"
  next="$major.$minor.$((patch + 1))"
  tag="v$next"
  echo "Auto-release: $latest_tag -> $tag (attempt $attempt)"

  # The tag pins origin/main as of THIS fetch — a main that advances during
  # the run is picked up by a later release, never by a retag.
  git tag -a "$tag" -m "Release $tag" origin/main

  if [ "$dry_run" -eq 1 ]; then
    echo "Auto-release DRY-RUN: would push tag $tag at $(git rev-parse --short origin/main). No GitHub Release is created (gh-1801: the binaries job owns creation, draft-first)."
    git tag -d "$tag" >/dev/null
    exit 0
  fi

  if git push origin "refs/tags/$tag"; then
    echo "Auto-release: pushed $tag — the tag-scoped publish/binaries jobs fire from it."
    # gh-1801: NO release is created here. This script resolves an EMPTY
    # asset list — the CLI tarballs/SPA zip do not exist until the tag-run
    # binaries/web-spa jobs build them. Creating the release now would
    # publish an EMPTY `latest` immediately, and `fa update` would 404 on
    # fa-<os>-<arch>.tar.gz for every user until the binaries backfilled
    # (the v1.0.630 window, 2026-10-23: empty latest from 09:11 until
    # 09:14–09:20). A warning-only variant leaves the same window — the
    # skip is hard. The binaries job owns creation, draft-first, and
    # publishes only after its asset upload lands (pinned by
    # test/release_empty_latest_guard_test.dart).
    exit 0
  fi
  echo "Tag push raced (tag likely appeared mid-run), re-deriving..."
  git tag -d "$tag" >/dev/null 2>&1 || true
done

echo "Auto-release failed after 3 attempts"
exit 1
