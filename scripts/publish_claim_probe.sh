#!/usr/bin/env bash
# Copyright (c) 2026, the Flutter Agent Harness authors.
# Use of this source code is governed by a MIT license that can be found
# in the LICENSE file.
#
# publish_claim_probe.sh — gh-2830's per-channel "already published for
# <tag|sha>?" probe (AC6). Zero new infrastructure: every channel reads an
# API the repo already trusts.
#
# Usage:
#   publish_claim_probe.sh --channel <c> [--tag <tag>] [--asset a,b]
#                          [--workflow wf.yml] [--title <displayTitle>]
#                          [--sha <sha>] [--self-run-id <id>]
#                          [--out <file>]
#
# Prints exactly one verdict on the last stdout line and (with --out, or
# GITHUB_OUTPUT) writes `claim=<v>` plus `claim_detail=<...>`:
#   claimed    the channel's artifact for this tag|sha already exists —
#              a second publication is a no-op (green, notice)
#   in-flight  a producer for this (workflow, title, sha) is queued or
#              running — ADOPT-WATCH it, never dispatch a second one,
#              never cancel (AC7/E4, gh-1903)
#   intent     a matching producer died (failure/canceled) WITHIN
#              INTENT_WINDOW_SECS (default 21600 = 6h, the dedupe-window
#              parity): its submit state is unobservable, so the next run
#              treats the channel as claimed/in-flight — NEVER as
#              unclaimed (AC11/E10: a killed producer cannot be followed
#              by a blind re-submit). Beyond the window the claim expires
#              and the next daily retries (E11's rerun path stays open).
#   unclaimed  nothing found — proceed
#   unknown    the probe API itself failed — the CALLER decides (E8: an
#              unknown claim on a green verdict lets the single-flight
#              holder proceed with a loud warning)
#
# Channels:
#   release-assets  gh release view <tag> --json assets — every --asset
#                   name present ⇒ claimed; release missing/absent assets
#                   ⇒ unclaimed (the ci.yml:5916 windows-app precedent,
#                   generalized)
#   pubdev          pub.dev serves <tag's version> ⇒ claimed
#                   (scripts/daily_plan.sh:48 precedent)
#   workflow-run    run history: matching (workflow, displayTitle, headSha)
#                   workflow_dispatch runs — in-flight/intent/claimed as
#                   above. --self-run-id excludes THIS run (a gate probing
#                   its own workflow must not find itself).
set -u

usage() {
  echo "usage: publish_claim_probe.sh --channel <release-assets|pubdev|workflow-run> [--tag T] [--asset a,b] [--workflow W] [--title T] [--sha S] [--self-run-id ID] [--out F]" >&2
  exit 2
}

channel=""; tag=""; assets=""; workflow=""; title=""; want_sha=""; self_run_id=""
out_file=""
while [ $# -gt 0 ]; do
  case "$1" in
    --channel) channel="$2"; shift 2 ;;
    --tag) tag="$2"; shift 2 ;;
    --asset) assets="$2"; shift 2 ;;
    --workflow) workflow="$2"; shift 2 ;;
    --title) title="$2"; shift 2 ;;
    --sha) want_sha="$2"; shift 2 ;;
    --self-run-id) self_run_id="$2"; shift 2 ;;
    --out) out_file="$2"; shift 2 ;;
    *) usage ;;
  esac
done
[ -n "$channel" ] || usage
[ -n "$out_file" ] || out_file="${GITHUB_OUTPUT:-}"
repo="${GITHUB_REPOSITORY:-${GH_REPO:-}}"
window_secs="${INTENT_WINDOW_SECS:-21600}"

iso_to_epoch() {
  date -u -d "$1" +%s 2>/dev/null && return 0
  date -u -j -f '%Y-%m-%dT%H:%M:%S%z' "$1" +%s 2>/dev/null
}

emit() { # $1 verdict, $2 detail
  echo "$1"
  if [ -n "$out_file" ]; then
    printf 'claim=%s\n' "$1" >> "$out_file"
    printf 'claim_detail=%s\n' "${2:-}" >> "$out_file"
  fi
}

case "$channel" in
  release-assets)
    [ -n "$tag" ] || usage
    if ! assets_json="$(gh release view "$tag" --repo "${repo:-}" --json assets \
        --jq '.assets[].name' 2>&1)"; then
      case "$assets_json" in
        *"Not Found"*|*"not found"*)
          echo "publish_claim_probe: no release for $tag — unclaimed"
          emit unclaimed "no-release-$tag"
          exit 0
          ;;
      esac
      echo "::warning::publish_claim_probe: release asset probe failed — unknown claim: $assets_json" >&2
      emit unknown "asset-probe-error"
      exit 0
    fi
    missing=""
    IFS=','
    set -f
    for a in $assets; do
      [ -n "$a" ] || continue
      printf '%s\n' "$assets_json" | grep -qxF "$a" || missing="$missing $a"
    done
    set +f
    if [ -z "$missing" ]; then
      echo "publish_claim_probe: release $tag already carries [${assets}] — claimed"
      emit claimed "release-assets:$tag"
    else
      echo "publish_claim_probe: release $tag missing [$missing ] — unclaimed"
      emit unclaimed "missing-assets:$tag"
    fi
    exit 0
    ;;

  pubdev)
    [ -n "$tag" ] || usage
    version="${tag#v}"
    if ! served="$(curl -fsS --retry 2 "https://pub.dev/api/packages/flutter_agent_harness" 2>/dev/null \
        | jq -r '.latest.version' 2>/dev/null)" || [ -z "$served" ]; then
      echo "::warning::publish_claim_probe: pub.dev read failed — unknown claim" >&2
      emit unknown "pubdev-read-error"
      exit 0
    fi
    if [ "$served" = "$version" ]; then
      echo "publish_claim_probe: pub.dev serves $served — claimed"
      emit claimed "pubdev:$served"
    else
      echo "publish_claim_probe: pub.dev serves $served, want $version — unclaimed"
      emit unclaimed "pubdev:$served!=$version"
    fi
    exit 0
    ;;

  workflow-run)
    [ -n "$workflow" ] || usage
    title_select=""
    if [ -n "$title" ]; then
      title_select=" | select(.displayTitle == \"${title}\")"
    fi
    sha_select=""
    if [ -n "$want_sha" ]; then
      sha_select=" | select(.headSha == \"${want_sha}\")"
    fi
    self_select=""
    if [ -n "$self_run_id" ]; then
      self_select=" | select(.databaseId != ${self_run_id})"
    fi
    if ! runs="$(gh run list --repo "${repo:-}" --workflow "$workflow" --event workflow_dispatch \
        --limit 30 \
        --json databaseId,createdAt,displayTitle,headSha,status,conclusion \
        --jq "[.[]${self_select}${title_select}${sha_select}] | sort_by(.createdAt) | .[]" 2>&1)"; then
      echo "::warning::publish_claim_probe: run-list probe failed — unknown claim: $runs" >&2
      emit unknown "run-list-error"
      exit 0
    fi
    : "${runs:=}"
    if [ -z "$runs" ]; then
      emit unclaimed "no-matching-run"
      exit 0
    fi
    # Any queued/in_progress match ⇒ in-flight (AC7/E4).
    if printf '%s\n' "$runs" | jq -es 'map(select(.status == "queued" or .status == "in_progress")) | if length > 0 then .[0] else empty end' \
        2>/dev/null | grep -q '"status"'; then
      flight_id="$(printf '%s\n' "$runs" | jq -sr 'map(select(.status == "queued" or .status == "in_progress")) | .[0].databaseId' 2>/dev/null)"
      echo "publish_claim_probe: producer already in flight (run ${flight_id:-?}) — adopt-watch, never a second dispatch (gh-2830/gh-1903)"
      emit in-flight "run:$flight_id"
      exit 0
    fi
    # Newest success ⇒ claimed.
    if printf '%s\n' "$runs" | jq -es 'map(select(.conclusion == "success")) | if length > 0 then .[-1] else empty end' \
        2>/dev/null | grep -q '"conclusion"'; then
      ok_id="$(printf '%s\n' "$runs" | jq -sr 'map(select(.conclusion == "success")) | .[-1].databaseId' 2>/dev/null)"
      echo "publish_claim_probe: a producer already completed this publication (run ${ok_id:-?}) — claimed"
      emit claimed "run:$ok_id"
      exit 0
    fi
    # Newest failed/canceled run within the intent window ⇒ intent (AC11).
    now=$(date -u +%s)
    newest_dead_id=""
    newest_dead=""
    while IFS="$(printf '\t')" read -r id created concl; do
      [ -n "$id" ] || continue
      # Strip fractional seconds (GitHub ISO stamps carry .mmm on some
      # endpoints; BSD date cannot parse them and GNU tolerates both).
      created="${created%%.*}"
      case "$created" in *Z) : ;; *) created="${created}Z" ;; esac
      ts=$(iso_to_epoch "$created") || continue
      [ -n "$ts" ] || continue
      if [ $((now - ts)) -le "$window_secs" ]; then
        newest_dead_id="$id"
        newest_dead="$concl"
      fi
    done <<EOF
$(printf '%s\n' "$runs" | jq -sr 'map(select(.conclusion == "failure" or .conclusion == "cancelled" or .conclusion == "canceled" or .conclusion == "timed_out")) | sort_by(.createdAt) | .[] | [.databaseId, .createdAt, .conclusion] | @tsv' 2>/dev/null)
EOF
    if [ -n "$newest_dead_id" ]; then
      echo "publish_claim_probe: producer died ($newest_dead, run $newest_dead_id) within the ${window_secs}s intent window — treating as in-flight, never unclaimed (AC11/E10)"
      emit intent "run:$newest_dead_id"
      exit 0
    fi
    emit unclaimed "no-live-no-intent"
    exit 0
    ;;

  *) usage ;;
esac
