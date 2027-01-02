#!/usr/bin/env bash
# gh-3227 selftest: scripts/run_sharded_tests.sh — the canonical sharded
# runner — keeps its fail-closed contracts red.
#
# Driven with a FAKE `dart` on PATH (records argv, never compiles) and a
# temp fixture cwd whose test/ tree holds only the fixture files (the
# runner's shard selection bin-packs uncovered files under ./test of the
# caller's cwd — the repo suite must never run here). No repo suite runs.
#   AC2  a bad shard index / empty selection fails closed and NEVER
#        invokes bare `dart test` (the gh-3224 whole-repo degradation);
#   AC1  the fixture cgroup (4-vCPU quota, lying nproc=333) bounds the
#        shim invocation to --concurrency=4 — never the 166-isolate
#        package default;
#   AC3  an un-smudged LFS pointer PNG in the scan roots is detected and
#        a real PNG is not.
# Exit 0 = every contract holds.
set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
RUNNER="$HERE/run_sharded_tests.sh"

fail() { echo "FAIL: $1" >&2; exit 1; }

[ -r "$RUNNER" ] || fail "missing $RUNNER"

FX="$(mktemp -d)"
trap 'rm -rf "$FX"' EXIT

# ── fake dart shim: records argv, fails on a mark ───────────────────────────
SHIM="$FX/bin"
mkdir -p "$SHIM"
cat > "$SHIM/dart" <<'EOF'
#!/usr/bin/env bash
printf 'dart %s\n' "$*" >> "${FAKE_DART_LOG:?}"
case "$*" in
  *"${FAKE_DART_FAIL_MARK:-__no_mark__}"*) exit "${FAKE_DART_FAIL_CODE:-1}" ;;
esac
exit 0
EOF
chmod +x "$SHIM/dart"

# ── fixture cwd + manifest: 2 shards, RELATIVE unit paths (cwd convention) ──
mkdir -p "$FX/test"
: > "$FX/test/a_test.dart"
: > "$FX/test/b_test.dart"
: > "$FX/test/c_test.dart"
MANIFEST="$FX/manifest.json"
python3 - "$MANIFEST" <<'EOF'
import json, sys
json.dump(
    {"shards": [["test/a_test.dart", "test/c_test.dart"],
                ["test/b_test.dart"]],
     "meta": {}},
    open(sys.argv[1], "w"))
EOF

# cgroup fixture (the gh-3209 container shape: quota 4 CPUs, nproc lies 333)
CG="$FX/sys"; PR="$FX/proc"
mkdir -p "$CG" "$PR"
printf '400000 100000\n' > "$CG/cpu.max"
printf 'max\n' > "$CG/memory.max"
printf '0.10\n' > "$PR/loadavg"

FAKE_DART_LOG="$FX/dart.log"

run_runner() { # logdir extra-args... (cwd = the fixture dir)
  local logdir="$1"; shift
  (
    cd "$FX" &&
    PATH="$SHIM:$PATH" FAKE_DART_LOG="$FAKE_DART_LOG" \
      FA_DETECT_CGROUP_ROOT="$CG" FA_DETECT_PROC_ROOT="$PR" \
      FA_DETECT_HOST_CORES=333 \
      bash "$RUNNER" --unit --log-dir "$logdir" --manifest "$MANIFEST" \
      --skip-lfs "$@"
  )
}

: > "$FAKE_DART_LOG"

# ── 1. happy path: 2 shards, both selected, both run, bounded concurrency ──
LOG="$FX/run1"
run_runner "$LOG" > "$FX/run1.out" 2>&1 ||
  fail "run1 exited non-zero (see $FX/run1.out)"
invocations=$(grep -c '^dart test' "$FAKE_DART_LOG")
[ "$invocations" -eq 2 ] ||
  fail "expected 2 dart invocations, got $invocations"
grep -q -- '--concurrency=4' "$FAKE_DART_LOG" ||
  fail "AC1: the 4-vCPU cgroup fixture must bound --concurrency=4 (nproc=333 must NOT leak in)"
grep -q -- '--exclude-tags integration' "$FAKE_DART_LOG" ||
  fail "unit shards must exclude integration tests"
grep -q "PASS" "$FX/run1.out" || fail "run1 summary must show PASS"
grep -q "shard summary" "$FX/run1.out" ||
  fail "run1 must print a summary table"

# ── 2. AC2: out-of-range shard index fails closed, dart NOT invoked ────────
: > "$FAKE_DART_LOG"
LOG="$FX/run2"
if run_runner "$LOG" --shards 0,4 > "$FX/run2.out" 2>&1; then
  fail "AC2: shard index 4 on a 2-shard manifest must fail"
fi
grep -q "out of range 0..1" "$FX/run2.out" ||
  fail "AC2: the range must be named (got: $(cat "$FX/run2.out"))"
[ -s "$FAKE_DART_LOG" ] &&
  fail "AC2: dart was invoked despite the failed selection — the gh-3224 hole"

# ── 3. AC2: a selection that yields NOTHING fails closed ───────────────────
# Fixture cwd with NO test/ tree: the manifest unit does not exist and the
# bin-pack finds nothing → empty selection (the gh-3224 empty-argv shape).
: > "$FAKE_DART_LOG"
GHOST="$FX/ghost"
mkdir -p "$GHOST"
GHOST_MANIFEST="$GHOST/manifest.json"
python3 - "$GHOST_MANIFEST" <<'EOF'
import json, sys
json.dump({"shards": [["test/never/ghost_test.dart"]], "meta": {}},
          open(sys.argv[1], "w"))
EOF
LOG="$FX/run3"
if (
  cd "$GHOST" &&
  PATH="$SHIM:$PATH" FAKE_DART_LOG="$FAKE_DART_LOG" \
    FA_DETECT_CGROUP_ROOT="$CG" FA_DETECT_PROC_ROOT="$PR" \
    FA_DETECT_HOST_CORES=333 \
    bash "$RUNNER" --unit --log-dir "$LOG" --manifest "$GHOST_MANIFEST" \
    --skip-lfs
) > "$FX/run3.out" 2>&1; then
  fail "AC2: an empty target selection must fail closed"
fi
grep -q "EMPTY target selection" "$FX/run3.out" ||
  fail "AC2: the empty-selection refusal must be named"
[ -s "$FAKE_DART_LOG" ] &&
  fail "AC2: dart was invoked on an empty selection"

# ── 4. a failing shard propagates: summary FAIL + non-zero exit ────────────
: > "$FAKE_DART_LOG"
LOG="$FX/run4"
if FAKE_DART_FAIL_MARK="c_test.dart" run_runner "$LOG" \
    > "$FX/run4.out" 2>&1; then
  fail "run4: a failing shard must fail the runner"
fi
grep -q "FAIL" "$FX/run4.out" ||
  fail "run4 summary must show the failing shard"

# ── 5. AC3: LFS pointer PNG detection ──────────────────────────────────────
mkdir -p "$FX/lfsroot"
printf 'version https://git-lfs.github.com/spec/v1\noid sha256:abc\nsize 123\n' \
  > "$FX/lfsroot/pointer.png"
n=$(LFS_SCAN_ROOTS="$FX/lfsroot" bash -c \
  '. scripts/run_sharded_tests.sh 2>/dev/null; detect_lfs_pointers')
[ "$n" = "1" ] || fail "AC3: expected 1 pointer PNG detected, got '$n'"
mkdir -p "$FX/pngroot"
printf '\x89PNG\r\n\x1a\n real image bytes real image bytes real bytes' \
  > "$FX/pngroot/real.png"
n=$(LFS_SCAN_ROOTS="$FX/pngroot" bash -c \
  '. scripts/run_sharded_tests.sh 2>/dev/null; detect_lfs_pointers')
[ "$n" = "0" ] ||
  fail "AC3: a real PNG must not be flagged as an LFS pointer"

echo "run_sharded_tests selftest: fail-closed contracts hold, green paths green"
