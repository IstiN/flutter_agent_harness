#!/usr/bin/env bash
# ── Shared cgroup-aware test concurrency detection (gh-3227) ────────────────
#
# Sourced by scripts/ci_fast_gate.sh and scripts/run_sharded_tests.sh.
# Two functions:
#   detect_effective_cpus   → echoes the effective CPU/RAM bound (one
#                             integer or nothing).
#   detect_test_concurrency → the `--concurrency` decision (one integer or
#                             NOTHING = caller keeps the package default).
#
# Why not plain nproc: on quota'd containers `nproc` returns the HOST
# core count (gh-3209: 333 inside a 4-vCPU/16-GB Actions container). The
# legacy load-only check then returned EMPTY on an idle box, leaving
# `dart test` at `max(1, numberOfProcessors ~/ 2)` ≈ 166 isolates per
# shard — the fan-out that OOM-killed the runner agent. This detector
# reads the EFFECTIVE limits first and never lets the host lie:
#
#   1. cgroup v2:  $CG/cpu.max            ("quota period" | "max period")
#   2. cgroup v1:  $CG/cpu/cpu.cfs_quota_us + cpu.cfs_period_us
#   3. RAM caps:   $CG/memory.max (v2, "max" = unlimited) or
#                  $PROC/meminfo MemAvailable — each Dart VM isolate can
#                  balloon to ~2 GB in this repo's heavy suites, so the
#                  safe isolate cap is floor(GiB / 2), minimum 2.
#   4. host cores: sysctl hw.ncpu | nproc (honored only as an upper
#                  bound; a cgroup limit below it always wins).
#
# Output contract (back-compat with the pre-gh-3227 detector):
#   - busy box (load1 ≥ bound/2)                           → prints 2
#   - any cgroup/RAM cap below the raw host nproc          → prints it
#     (on hosts with ≤16 real cores the cap is clamped to the legacy
#     package default max(2, cores/2) — the detector only ever TIGHTENS
#     vs the old empty-output behavior, never loosens)
#   - no cgroup info at all, cores > 16 (nproc-lie host)   → prints 16
#   - unconstrained, idle, ≤16 cores                       → prints
#     NOTHING (package default — byte-for-byte legacy behavior)
#
# Test knobs (no root / no mocking needed — scripts/
# detect_test_concurrency_selftest.sh drives them with synthetic
# sysfs/procfs fixtures):
#   FA_DETECT_CGROUP_ROOT  cgroup root       (default /sys/fs/cgroup)
#   FA_DETECT_PROC_ROOT    proc root         (default /proc)
#   FA_DETECT_HOST_CORES   host core count   (default: probe sysctl/nproc)
#
# NOTE: the impl writes `_DETECT_BOUND`/`_DETECT_CAPPED` in the CALLER's
# shell (never under `$( )` — a subshell would drop the globals).

_detect_cpus_impl() {
  local cgroup="${FA_DETECT_CGROUP_ROOT:-/sys/fs/cgroup}"
  local proc="${FA_DETECT_PROC_ROOT:-/proc}"
  _DETECT_CAPPED=0
  _DETECT_BOUND=""

  # ── host cores (upper bound only — a container's nproc lies) ───────────
  local cores=""
  if [ -n "${FA_DETECT_HOST_CORES:-}" ]; then
    cores="$FA_DETECT_HOST_CORES"
  elif command -v sysctl >/dev/null 2>&1; then
    cores=$(sysctl -n hw.ncpu 2>/dev/null)
  fi
  if [ -z "$cores" ] && command -v nproc >/dev/null 2>&1; then
    cores=$(nproc 2>/dev/null)
  fi
  case "$cores" in ''|*[!0-9]*) cores="" ;; esac

  # ── cgroup CPU quota (v2 then v1) ──────────────────────────────────────
  local cpu_cap=""
  local q p
  if [ -r "$cgroup/cpu.max" ]; then
    q=$(awk '{print $1}' "$cgroup/cpu.max" 2>/dev/null)
    p=$(awk '{print $2}' "$cgroup/cpu.max" 2>/dev/null)
    if [ -n "$q" ] && [ "$q" != "max" ] && [ -n "$p" ] && [ "$p" -gt 0 ] \
       2>/dev/null; then
      cpu_cap=$((q / p))
      [ "$cpu_cap" -lt 1 ] && cpu_cap=1
    fi
  elif [ -r "$cgroup/cpu/cpu.cfs_quota_us" ] && \
       [ -r "$cgroup/cpu/cpu.cfs_period_us" ]; then
    q=$(cat "$cgroup/cpu/cpu.cfs_quota_us" 2>/dev/null)
    p=$(cat "$cgroup/cpu/cpu.cfs_period_us" 2>/dev/null)
    if [ -n "$q" ] && [ "$q" != "-1" ] && [ "$q" -gt 0 ] && [ -n "$p" ] &&
       [ "$p" -gt 0 ] 2>/dev/null; then
      cpu_cap=$((q / p))
      [ "$cpu_cap" -lt 1 ] && cpu_cap=1
    fi
  fi

  # ── RAM cap (v2 memory.max, else MemAvailable) ─────────────────────────
  local mem_cap=""
  local mem_bytes=""
  if [ -r "$cgroup/memory.max" ]; then
    mem_bytes=$(cat "$cgroup/memory.max" 2>/dev/null)
    [ "$mem_bytes" = "max" ] && mem_bytes=""
  fi
  if [ -z "$mem_bytes" ] && [ -r "$proc/meminfo" ]; then
    mem_bytes=$(awk '/^MemAvailable:/ {print $2 * 1024}' "$proc/meminfo" \
      2>/dev/null)
  fi
  case "$mem_bytes" in ''|*[!0-9]*) mem_bytes="" ;; esac
  if [ -n "$mem_bytes" ]; then
    # floor(GiB / 2), minimum 2 — one Dart VM isolate can balloon ~2 GB.
    mem_cap=$((mem_bytes / 1073741824 / 2))
    [ "$mem_cap" -lt 2 ] && mem_cap=2
  fi

  # ── combine: the tightest cap wins, cores are only an upper bound ──────
  local cap=""
  if [ -n "$cpu_cap" ] && [ -n "$mem_cap" ]; then
    if [ "$cpu_cap" -le "$mem_cap" ]; then cap="$cpu_cap"; else cap="$mem_cap"; fi
  else
    cap="${cpu_cap:-$mem_cap}"
  fi

  if [ -n "$cap" ]; then
    _DETECT_CAPPED=1
    if [ -n "$cores" ] && [ "$cores" -gt 0 ] && [ "$cap" -gt "$cores" ]; then
      cap="$cores"
    fi
    # ≤16 real cores: clamp to the legacy package default — the detector
    # must never loosen an unconstrained host's fan-out.
    if [ -n "$cores" ] && [ "$cores" -le 16 ]; then
      local legacy=$((cores / 2))
      [ "$legacy" -lt 2 ] && legacy=2
      if [ "$cap" -gt "$legacy" ]; then cap="$legacy"; fi
    fi
    _DETECT_BOUND="$cap"
    return 0
  fi

  if [ -n "$cores" ]; then
    _DETECT_BOUND="$cores"
  fi
  # No cores and no caps: _DETECT_BOUND stays EMPTY.
}

detect_effective_cpus() {
  _detect_cpus_impl
  echo "${_DETECT_BOUND:-}"
}

# The --concurrency decision (see the file header for the full contract):
# prints ONE integer or NOTHING (= caller keeps the package default).
detect_test_concurrency() {
  _detect_cpus_impl
  local bound="${_DETECT_BOUND:-}"

  # ── load-aware downgrade (legacy behavior, on the effective bound) ─────
  if [ -n "$bound" ]; then
    local load1=""
    if command -v sysctl >/dev/null 2>&1 && [ -z "${FA_DETECT_PROC_ROOT:-}" ];
    then
      load1=$(sysctl -n vm.loadavg 2>/dev/null | awk '{print int($2)}')
    elif [ -r "${FA_DETECT_PROC_ROOT:-/proc}/loadavg" ]; then
      load1=$(awk '{print int($1)}' "${FA_DETECT_PROC_ROOT:-/proc}/loadavg")
    fi
    if [ -n "$load1" ] && [ "$load1" -ge $((bound / 2)) ]; then
      echo 2
      return 0
    fi
  fi

  if [ -z "$bound" ]; then
    return 0                       # no info at all → package default
  fi
  if [ "${_DETECT_CAPPED:-0}" = "1" ]; then
    echo "$bound"                  # a real cgroup/RAM cap → pass it on
  elif [ "$bound" -gt 16 ]; then
    # No cap info on a suspiciously wide host (nproc=333 class): the
    # package default (~cores/2 isolates) is exactly the gh-3209 OOM.
    echo 16
  fi
  # Otherwise: EMPTY — idle, unconstrained, ≤16 cores → package default.
}
