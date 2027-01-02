#!/usr/bin/env bash
# gh-3227 AC1 selftest: the shared cgroup-aware detect_test_concurrency
# must bound `dart test` fan-out from the EFFECTIVE container limits
# (cgroup v2 cpu.max / cgroup v1 cpu.cfs_quota_us + memory), never from a
# lying host `nproc` (gh-3209: nproc=333 inside a 4-vCPU/16-GB Actions
# container → 166 isolates per shard → runner OOM).
#
# Builds synthetic sysfs/procfs fixture trees in a temp dir and drives
# scripts/lib/detect_test_concurrency.sh through its env knobs
# (FA_DETECT_CGROUP_ROOT / FA_DETECT_PROC_ROOT / FA_DETECT_HOST_CORES).
# Exit 0 = every red contract stays red, every green path green.
set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
LIB="$HERE/lib/detect_test_concurrency.sh"

fail() { echo "FAIL: $1" >&2; exit 1; }

[ -r "$LIB" ] || fail "missing $LIB — source the shared detection library"
# shellcheck disable=SC1091
. "$LIB"

FX="$(mktemp -d)"
trap 'rm -rf "$FX"' EXIT

# One fixture cell: cgroup tree + proc tree + host-core override.
run_case() { # name expected expected_nonempty
  local name="$1" expected="$2"
  local out
  out="$(FA_DETECT_CGROUP_ROOT="$FX/$name/sys" \
    FA_DETECT_PROC_ROOT="$FX/$name/proc" \
    FA_DETECT_HOST_CORES="${HOST_CORES:-}" \
    detect_test_concurrency)"
  local status=$?
  if [ "$status" -ne 0 ]; then
    fail "$name: detect_test_concurrency exited $status"
  fi
  if [ "$expected" = "<empty>" ]; then
    [ -z "$out" ] || fail "$name: expected EMPTY (no flag), got '$out'"
  else
    [ -n "$out" ] || fail "$name: expected '$expected', got EMPTY"
    [ "$out" = "$expected" ] ||
      fail "$name: expected '$expected', got '$out'"
  fi
  echo "ok: $name -> ${out:-<empty>}"
}

mkcase() { # name host_cores
  mkdir -p "$FX/$1/sys" "$FX/$1/proc"
  HOST_CORES="$2"
}

# ── gh-3209 primary regression: 4-vCPU cgroup v2, lying nproc=333 ──────────
mkcase v2_quad 333
printf '400000 100000\n' > "$FX/v2_quad/sys/cpu.max"
printf '17179869184\n' > "$FX/v2_quad/sys/memory.max" # 16 GiB
awk 'BEGIN { print "MemAvailable:  15262280 kB" }' > "$FX/v2_quad/proc/meminfo"
run_case v2_quad 4

# ── cgroup v1 quota/period: 2 CPUs ─────────────────────────────────────────
mkcase v1_two 333
mkdir -p "$FX/v1_two/sys/cpu"
printf '200000\n' > "$FX/v1_two/sys/cpu/cpu.cfs_quota_us"
printf '100000\n' > "$FX/v1_two/sys/cpu/cpu.cfs_period_us"
run_case v1_two 2

# ── memory-capped only: unlimited cpu.max, 2 GiB memory.max → RAM cap 2 ────
mkcase mem_cap 333
printf 'max 100000\n' > "$FX/mem_cap/sys/cpu.max"
printf '2147483648\n' > "$FX/mem_cap/sys/memory.max" # 2 GiB
awk 'BEGIN { print "MemAvailable:  1048576 kB" }' > "$FX/mem_cap/proc/meminfo"
run_case mem_cap 2

# ── busy box downgrade: load ≥ cores/2 → 2 (legacy behavior kept) ──────────
mkcase busy 4
printf '400000 100000\n' > "$FX/busy/sys/cpu.max"
printf '2.10\n' > "$FX/busy/proc/loadavg"
run_case busy 2

# ── unconstrained idle ≤16-core host keeps the EMPTY package-default contract
mkcase idle_laptop 8
printf '0.10 0.20 0.30 1/100 200\n' > "$FX/idle_laptop/proc/loadavg"
run_case idle_laptop "<empty>"

# ── nproc-lie host with NO cgroup info: defensive 16 ceiling ───────────────
mkcase naked_333 333
printf '0.10 0.20 0.30 1/100 200\n' > "$FX/naked_333/proc/loadavg"
run_case naked_333 16

# ── cgroup present but unlimited everywhere: EMPTY (honest no-cap box) ─────
mkcase unlimited 4
printf 'max 100000\n' > "$FX/unlimited/sys/cpu.max"
printf 'max\n' > "$FX/unlimited/sys/memory.max"
printf '0.10\n' > "$FX/unlimited/proc/loadavg"
run_case unlimited "<empty>"

echo "all red exits stay red, green paths stay green"
