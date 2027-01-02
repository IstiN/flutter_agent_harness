#!/usr/bin/env bash
# ╔═══════════════════════════════════════════════════════════════════════════╗
# ║  Canonical cgroup-aware sharded test runner (gh-3227)                      ║
# ╚═══════════════════════════════════════════════════════════════════════════╝
#
# THE single deterministic entrypoint for local/agent sharded test runs —
# replaces hand-rolled `for i in 0 1 2 3; do dart test $(python3
# scripts/shard_files.py … $i) & done` loops, whose unquoted command
# substitution silently ran the WHOLE 18,437-test repository suite when a
# shard index was off by one (gh-3224) and whose missing --concurrency
# spawned ~166 isolates per shard inside a 4-vCPU container (gh-3209).
#
# Usage:
#   bash scripts/run_sharded_tests.sh --unit            # 4× dart test
#                                                       #  (test_shards.json)
#   bash scripts/run_sharded_tests.sh --integration     # 3× integration shards
#   bash scripts/run_sharded_tests.sh --all             # unit + integration
#
#   --shards 0,1,2,3      subset of shard indexes (default: all)
#   --concurrency N       per-shard dart test --concurrency (default:
#                         cgroup-aware detect_test_concurrency — EMPTY keeps
#                         the package default on unconstrained idle hosts)
#   --jobs N              max parallel shard PROCESSES (default: bounded so
#                         shards × concurrency never exceed the effective
#                         CPU/RAM budget; 1..4)
#   --log-dir DIR         per-shard logs + targets + exit files
#                         (default build/sharded-tests/<timestamp>)
#   --manifest PATH       manifest override (unit default
#                         scripts/test_shards.json, integration
#                         scripts/test_integration_shards.json)
#   --dry-run             print per-shard target lists, run nothing
#   --skip-lfs            skip the Git LFS pointer-PNG preflight (AC3)
#
# Guarantees (the reason this script exists):
#   AC1  concurrency comes from the SHARED cgroup-aware detector
#        (scripts/lib/detect_test_concurrency.sh) — a quota'd container
#        gets a bounded fan-out, never host-nproc-derived defaults.
#   AC2  shard targets are captured to a FILE and the selector's exit
#        code + non-empty output are verified BEFORE any `dart test`
#        invocation — a bad shard index or empty selection fails closed
#        and NEVER degrades to bare `dart test` over the whole repo.
#   AC3  un-smudged Git LFS pointer PNGs under test/ and flutter_app/ are
#        pulled when git-lfs is available (graceful warning otherwise).
#   AC4  per-shard logs + a summary exit table; non-zero exit if any
#        shard failed.

set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$HERE/.." && pwd)"
# shellcheck source=scripts/lib/detect_test_concurrency.sh
. "$HERE/lib/detect_test_concurrency.sh"

UNIT_MANIFEST="$REPO_ROOT/scripts/test_shards.json"
INTEG_MANIFEST="$REPO_ROOT/scripts/test_integration_shards.json"

RUNNER_MODE=""
RUNNER_SHARDS=""
RUNNER_CONCURRENCY=""
RUNNER_JOBS=""
RUNNER_LOG_DIR=""
RUNNER_DRY_RUN=0
RUNNER_SKIP_LFS=0

usage() { sed -n '2,40p' "$HERE/run_sharded_tests.sh" | sed 's/^# \{0,1\}//'; }

die() { echo "ERROR: $1" >&2; exit 2; }

count_shards() {
  python3 -c '
import json, sys
with open(sys.argv[1]) as f:
    print(len(json.load(f)["shards"]))
' "$1"
}

# ── AC3: Git LFS pointer-PNG preflight ──────────────────────────────────────
# Roots are env-overidable (LFS_SCAN_ROOTS) so the hermetic selftest can
# point the scan at a fixture tree.
detect_lfs_pointers() {
  local roots="${LFS_SCAN_ROOTS:-test flutter_app}"
  local n=0 f
  while IFS= read -r -d '' f; do
    if head -c 100 "$f" 2>/dev/null | grep -q "https://git-lfs"; then
      n=$((n + 1))
    fi
  done < <(find $roots -name '*.png' -size -200c -print0 2>/dev/null)
  echo "$n"
}

pull_lfs_fixtures() {
  [ "$RUNNER_SKIP_LFS" -eq 1 ] && return 0
  local n
  n=$(detect_lfs_pointers)
  [ "$n" -eq 0 ] && return 0
  echo "🖼  $n un-smudged Git LFS pointer PNG(s) under test/ + flutter_app/"
  if ! git lfs version >/dev/null 2>&1; then
    echo "⚠  git-lfs not available — cannot pull fixtures; LFS-gated suites" \
         "(goldens, omp_reg_parity) may fail until you run \`git lfs pull\`" >&2
    return 0
  fi
  if ! git lfs pull --include="test/**/*.png,flutter_app/**/*.png" >/dev/null \
      2>&1; then
    echo "⚠  git lfs pull failed (no remote / offline?) — continuing;" \
         "LFS-gated suites may fail until fixtures are smudged" >&2
  fi
}

# ── AC2: fail-closed shard target selection ─────────────────────────────────
# Returns: 0 selected (targets file written), 2 selection failed (never run),
#          0 with empty targets for a fully-quarantined integration shard.
select_shard_targets() { # mode idx manifest logdir
  local mode="$1" idx="$2" manifest="$3" logdir="$4"
  local tfile="$logdir/shard-$idx.targets"
  local errfile="$logdir/shard-$idx.select.err"
  local raw="$logdir/shard-$idx.select.raw"
  local -a selector_flags=()
  [ "$mode" = "integration" ] &&
    selector_flags=(--tags integration --exclude browser_ext --exclude-tag llm)

  if ! python3 "$HERE/shard_files.py" "$manifest" "$idx" \
      "${selector_flags[@]+"${selector_flags[@]}"}" \
      > "$raw" 2> "$errfile"; then
    echo "❌ shard $idx: target selection FAILED — refusing to invoke dart test" \
         "(empty argv would run the WHOLE repository suite, gh-3224)" >&2
    cat "$errfile" >&2
    return 2
  fi

  if [ "$mode" = "integration" ]; then
    # ci.yml parity: the quarantine filter drops flake-quarantined files.
    if ! python3 "$HERE/apply_quarantine.py" < "$raw" > "$tfile" \
        2>> "$errfile"; then
      echo "❌ shard $idx: quarantine filter failed — refusing to invoke dart test" >&2
      cat "$errfile" >&2
      return 2
    fi
  else
    mv "$raw" "$tfile"
  fi

  if [ ! -s "$tfile" ]; then
    if [ "$mode" = "integration" ]; then
      echo "shard $idx fully quarantined — nothing to run"
      : > "$tfile"
      return 0
    fi
    echo "❌ shard $idx: EMPTY target selection — refusing to invoke dart test" \
         "(gh-3224: empty argv = whole-repo run)" >&2
    return 2
  fi
  return 0
}

# ── one shard: select + run + record exit ───────────────────────────────────
run_one_shard() { # mode idx manifest logdir conc
  local mode="$1" idx="$2" manifest="$3" logdir="$4" conc="$5"
  local exit_file="$logdir/shard-$idx.exit"
  local log_file="$logdir/shard-$idx.log"
  local targets

  if ! select_shard_targets "$mode" "$idx" "$manifest" "$logdir"; then
    echo 2 > "$exit_file"
    return 2
  fi
  targets="$(cat "$logdir/shard-$idx.targets")"

  if [ "$RUNNER_DRY_RUN" -eq 1 ]; then
    echo "[dry-run] shard $idx targets:"
    sed 's/^/    /' "$logdir/shard-$idx.targets"
    echo 0 > "$exit_file"
    return 0
  fi

  local -a dart_flags=()
  if [ "$mode" = "unit" ]; then
    dart_flags=(--exclude-tags integration)
  else
    dart_flags=(--tags integration --exclude-tags browser-ext,llm)
  fi
  printf 'shard %s → %s\n' "$idx" \
    "dart test ${conc:+--concurrency=$conc} ${dart_flags[*]} <targets>" \
    > "$log_file"
  # The validated target list expands UNQUOTED (word-split): dart test
  # does not split a single multi-line argument (a quoted "$targets" is
  # resolved as ONE nonexistent path — the full-suite dogfood run caught
  # this), and ci.yml's own shard legs rely on the same word-split inside
  # scripts/load_drop_retry.sh ("TARGETS expand unquoted — by design").
  # Safe here BECAUSE the selection above is fail-closed: exit code and
  # non-empty targets were verified before this line (gh-3224's empty
  # argv can never reach it).
  dart test ${conc:+--concurrency=$conc} "${dart_flags[@]}" \
    --reporter compact $targets >> "$log_file" 2>&1
  local rc=$?
  echo "$rc" > "$exit_file"
  return "$rc"
}

# ── one suite (unit or integration): parallel shards + summary table ────────
run_suite() { # mode shards manifest logdir conc jobs
  local mode="$1" shards="$2" manifest="$3" logdir="$4" conc="$5" jobs="$6"
  local idx
  echo "▶ $mode suite: manifest $(basename "$manifest"), shards [$shards]," \
       "concurrency ${conc:-default}, max-parallel $jobs, logs $logdir"
  for idx in $shards; do
    while [ "$(jobs -rp | wc -l)" -ge "$jobs" ]; do
      wait -n || true
    done
    run_one_shard "$mode" "$idx" "$manifest" "$logdir" "$conc" &
  done
  wait

  local rc_total=0 e status
  printf '\n=== %s shard summary ===\n' "$mode"
  for idx in $shards; do
    if [ -r "$logdir/shard-$idx.exit" ]; then
      e="$(cat "$logdir/shard-$idx.exit")"
      if [ "$e" = "0" ]; then status="PASS"; else status="FAIL(exit $e)"; fi
    else
      e="1"; status="FAIL(no exit recorded)"
    fi
    printf '  shard %-3s %s   log: %s\n' "$idx" "$status" \
      "$logdir/shard-$idx.log"
    [ "$e" = "0" ] || rc_total=1
  done
  return "$rc_total"
}

default_jobs() { # conc → bounded parallel shard processes
  local conc="$1" cpus
  cpus="$(detect_effective_cpus)"
  [ -n "$cpus" ] || cpus=4
  local half=$((cpus / 2))
  [ "$half" -lt 1 ] && half=1
  local j
  if [ -n "$conc" ]; then
    j=$((cpus / conc))
  else
    j="$half"
  fi
  [ "$j" -lt 1 ] && j=1
  [ "$j" -gt 4 ] && j=4
  echo "$j"
}

main() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --unit) RUNNER_MODE="unit" ;;
      --integration) RUNNER_MODE="integration" ;;
      --all) RUNNER_MODE="all" ;;
      --shards) RUNNER_SHARDS="$2"; shift ;;
      --shards=*) RUNNER_SHARDS="${1#*=}" ;;
      --concurrency) RUNNER_CONCURRENCY="$2"; shift ;;
      --concurrency=*) RUNNER_CONCURRENCY="${1#*=}" ;;
      --jobs) RUNNER_JOBS="$2"; shift ;;
      --jobs=*) RUNNER_JOBS="${1#*=}" ;;
      --log-dir) RUNNER_LOG_DIR="$2"; shift ;;
      --log-dir=*) RUNNER_LOG_DIR="${1#*=}" ;;
      --manifest) RUNNER_MANIFEST="$2"; shift ;;
      --manifest=*) RUNNER_MANIFEST="${1#*=}" ;;
      --dry-run) RUNNER_DRY_RUN=1 ;;
      --skip-lfs) RUNNER_SKIP_LFS=1 ;;
      -h|--help) usage; exit 0 ;;
      *) die "unknown argument: $1 (see --help)" ;;
    esac
    shift
  done
  [ -n "$RUNNER_MODE" ] || die "pick a mode: --unit | --integration | --all"
  RUNNER_MANIFEST="${RUNNER_MANIFEST:-}"
  RUNNER_LOG_DIR="${RUNNER_LOG_DIR:-$REPO_ROOT/build/sharded-tests/$(date +%Y%m%d-%H%M%S)}"
  mkdir -p "$RUNNER_LOG_DIR"
  # No `cd` here: shard_files.py bin-packs uncovered files under ./test of
  # the CALLER's cwd (same contract as plain `dart test` — run from the
  # repo root; the hermetic selftest runs from a fixture cwd).

  pull_lfs_fixtures

  local failed=0 ran=0
  if [ "$RUNNER_MODE" = "unit" ] || [ "$RUNNER_MODE" = "all" ]; then
    ran=1
    run_unit_suite || failed=1
  fi
  if [ "$RUNNER_MODE" = "integration" ] || [ "$RUNNER_MODE" = "all" ]; then
    ran=1
    run_integration_suite || failed=1
  fi
  [ "$ran" -eq 1 ] || die "nothing to do"
  exit "$failed"
}

run_unit_suite() {
  local manifest="${RUNNER_MANIFEST:-$UNIT_MANIFEST}"
  [ -r "$manifest" ] || die "unit manifest not readable: $manifest"
  local shards
  shards="$(resolve_shards "$manifest")" || return 2
  local conc="${RUNNER_CONCURRENCY:-$(detect_test_concurrency)}"
  local jobs="${RUNNER_JOBS:-$(default_jobs "$conc")}"
  local logdir="$RUNNER_LOG_DIR/unit"
  mkdir -p "$logdir"
  run_suite unit "$shards" "$manifest" "$logdir" "$conc" "$jobs"
}

run_integration_suite() {
  local manifest="${RUNNER_MANIFEST:-$INTEG_MANIFEST}"
  [ -r "$manifest" ] || die "integration manifest not readable: $manifest"
  local shards
  shards="$(resolve_shards "$manifest")" || return 2
  local conc="${RUNNER_CONCURRENCY:-$(detect_test_concurrency)}"
  local jobs="${RUNNER_JOBS:-$(default_jobs "$conc")}"
  local logdir="$RUNNER_LOG_DIR/integration"
  mkdir -p "$logdir"
  run_suite integration "$shards" "$manifest" "$logdir" "$conc" "$jobs"
}

# Default shard list = ALL indexes of the manifest (0..N-1, 0-indexed);
# a --shards entry outside that range fails fast (AC2) with the same
# 0..N-1 (0-indexed) message shard_files.py uses.
resolve_shards() { # manifest → echoes shard list on stdout
  local manifest="$1" count idx
  count="$(count_shards "$manifest")" || {
    echo "ERROR: cannot read shard count from $manifest" >&2
    return 2
  }
  if [ -n "${RUNNER_SHARDS:-}" ]; then
    local IFS=','
    for idx in $RUNNER_SHARDS; do
      case "$idx" in ''|*[!0-9]*)
        echo "ERROR: shard index '$idx' is not a non-negative integer" \
             "(manifest $manifest is 0-indexed 0..$((count - 1)))" >&2
        return 2 ;;
      esac
      if [ "$idx" -ge "$count" ]; then
        echo "ERROR: shard index $idx out of range 0..$((count - 1)) in $manifest (0-indexed)" >&2
        return 2
      fi
    done
    local IFS=' '
    echo "$RUNNER_SHARDS" | tr ',' ' '
  else
    seq 0 $((count - 1))
  fi
}

# Sourced (selftest) → functions only; executed → main.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
fi
