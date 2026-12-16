#!/usr/bin/env bash
# duration_budget_selftest.sh — fixture self-test for the gh-1300 shard
# duration-budget gate (check_shard_durations.py).
#
# Proves, on fabricated dart-json reports (no CI, no real shards):
#   AC1 a breaching shard FAILS the gate (exit 1) and the issue body
#       carries measured-vs-budget numbers + the slowest-tests table;
#   AC2 a fitting shard passes (exit 0) and writes no issue body;
#   AC3 the warn band (>= warn_fraction of budget) passes but warns
#       loudly in the summary;
#   AC4 an unbudgeted shard is a loud failure (a new shard cannot sneak
#       past the ratchet);
#   AC5 --update-budgets is down-only: it lowers and adds, refuses to
#       raise;
#   AC6 an unbudgeted-shard breach renders the issue body's budget/over
#       cells as "—" (never the float("inf") sentinel garbage);
#   AC7 the slowest-tests table (summary + issue body) carries rows from
#       the BREACHING shards only, matching its "(breaching shards)"
#       header;
#   AC8 --expect scopes the "budgeted shard did not run" check to the
#       invocation's OWN shards (gh-2777): a sibling leg's budget entries
#       in the shared file no longer false-fail a leg that never runs
#       them — the cross-leg red that auto-filed gh-2777 (the [ENH]
#       issue body renders with EMPTY tables: failures, no breach);
#   AC9 without --expect the blanket check still holds (every budgeted
#       shard must run) — single-invocation callers keep the old teeth;
#   AC10 an --expect-ed shard that did not run still fails loudly (a
#       dropped shard leaves its OWN leg's ratchet loudly, never
#       silently);
#   AC11 the prefixed gate (--shard-prefix hostile-, gh-273/gh-278
#       namespace mode) on the SAME shared budgets file is green —
#       bare-digit budgets are invisible to it, and its output never
#       renders or demands the other namespace's shards;
#   AC12 the prefixed gate still ENFORCES its namespace: a budgeted
#       hostile shard with no report fails, and an unbudgeted hostile
#       shard that ran fails (scoping must not open a ratchet bypass);
#   AC13 --update-budgets with a prefix writes prefixed keys and never
#       touches the other namespace's entries;
#   AC14 a single-file report keys its stem ("integration.json" ->
#       "integration"); the stem key is owned and enforced, and a
#       prefixed gate refuses a foreign stem-keyed report;
#   AC15 --expect and --shard-prefix together are refused loudly (the
#       gh-2777 + gh-278 union allows ONE scoping per invocation).
# Same discipline as check_lockfiles_selftest.sh (#1100 pattern): the
# gate's own red exits are fixture-tested so the check cannot rot
# silently.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
GATE="$HERE/check_shard_durations.py"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fails=0
check() { # check <desc> <condition-exit-code: 0 = pass>
  if [ "$2" = "0" ]; then
    echo "  ok: $1"
  else
    echo "  FAIL: $1"
    fails=$((fails + 1))
  fi
}
check_fail() { # check_fail <desc> <exit-code: non-zero = pass>
  if [ "$2" != "0" ]; then
    echo "  ok: $1"
  else
    echo "  FAIL: $1"
    fails=$((fails + 1))
  fi
}

# ── fixture: one dart-json shard report with two sequential tests ────────
# 90 s wall (100 ms → 90_100 ms): "slow case" 60 s + "quick case" 30 s.
make_report() { # make_report <path>
  cat >"$1" <<'EOF'
{"type":"suite","suite":{"id":1,"path":"test/integration/slow_suite_test.dart","platform":"vm"}}
{"type":"suite","suite":{"id":2,"path":"test/integration/quick_suite_test.dart","platform":"vm"}}
{"type":"testStart","test":{"id":10,"name":"slow case","suiteID":1},"time":100}
{"type":"testDone","testID":10,"result":"success","hidden":false,"time":60100}
{"type":"testStart","test":{"id":11,"name":"quick case","suiteID":2},"time":60100}
{"type":"testDone","testID":11,"result":"success","hidden":false,"time":90100}
EOF
}

python3 - "$GATE" <<'EOF' || { echo "FAIL: $GATE missing"; exit 1; }
import os, sys
sys.exit(0 if os.path.isfile(sys.argv[1]) else 1)
EOF
[ $? = 0 ] || { echo "gate script missing — self-test cannot run"; exit 1; }

budgets0="$TMP/budgets0.json"
echo '{"_meta": {"law": "down-only"}, "warn_fraction": 0.9, "shards": {"0": 60.0}}' >"$budgets0"

# ── AC1: breach (wall 90 s vs budget 60 s) fails and files the body ──────
make_report "$TMP/integration-shard-0.json"
out="$TMP/summary-a.txt"
body="$TMP/issue-a.md"
python3 "$GATE" --budgets "$budgets0" --issue-body "$body" --run-url \
  "https://ci.example/run/1" "$TMP/integration-shard-0.json" >"$out" 2>&1
check_fail "AC1 breach exits 1" "$?"
grep -q "FAIL" "$out"
check "AC1 summary carries a FAIL line" "$?"
grep -q "| 0 | 90.0 |" "$out"
check "AC1 summary carries the measured wall" "$?"
test -f "$body"
check "AC1 issue body written on breach" "$?"
grep -q "90.0" "$body" && grep -q "60.0" "$body"
check "AC1 body carries measured-vs-budget numbers" "$?"
grep -q "slowest" "$body"
check "AC1 body carries the slowest-tests table" "$?"
grep -q "\[ENH\]" "$body"
check "AC1 body names the [ENH] optimization issue" "$?"
grep -q "https://ci.example/run/1" "$body"
check "AC1 body carries the run link" "$?"
grep -qE "slow case|quick case" "$body"
check "AC1 body lists the actual slow tests" "$?"

# ── AC2: fit (same report vs budget 300 s) passes, no body ───────────────
make_report "$TMP/integration-shard-1.json"
budgets1="$TMP/budgets1.json"
echo '{"_meta": {}, "warn_fraction": 0.9, "shards": {"1": 300.0}}' >"$budgets1"
out="$TMP/summary-b.txt"
body="$TMP/issue-b.md"
python3 "$GATE" --budgets "$budgets1" --issue-body "$body" \
  "$TMP/integration-shard-1.json" >"$out" 2>&1
check "AC2 fit exits 0" "$?"
grep -q "RESULT: OK" "$out"
check "AC2 summary says OK" "$?"
test ! -f "$body"
check "AC2 no issue body on a green run" "$?"

# ── AC3: warn band (wall 90 s vs budget 100 s) passes but warns ──────────
make_report "$TMP/integration-shard-2.json"
budgets2="$TMP/budgets2w.json"
echo '{"_meta": {}, "warn_fraction": 0.9, "shards": {"2": 100.0}}' >"$budgets2"
out="$TMP/summary-c.txt"
python3 "$GATE" --budgets "$budgets2" "$TMP/integration-shard-2.json" \
  >"$out" 2>&1
check "AC3 warn-band run exits 0" "$?"
grep -q "WARN" "$out"
check "AC3 warn-band summary carries a WARN line" "$?"

# ── AC4: an unbudgeted shard fails loudly ────────────────────────────────
make_report "$TMP/integration-shard-9.json"
budgets9="$TMP/budgets9.json"
echo '{"_meta": {}, "warn_fraction": 0.9, "shards": {}}' >"$budgets9"
out="$TMP/summary-d.txt"
python3 "$GATE" --budgets "$budgets9" "$TMP/integration-shard-9.json" \
  >"$out" 2>&1
check_fail "AC4 unbudgeted shard exits 1" "$?"
grep -q "has no budget" "$out"
check "AC4 summary names the missing budget" "$?"

# ── AC5: --update-budgets is down-only ───────────────────────────────────
# AC5a: an unbudgeted shard is ADDED at measured x 1.2.
echo '{"_meta": {}, "warn_fraction": 0.9, "shards": {}}' >"$TMP/b3.json"
python3 "$GATE" --budgets "$TMP/b3.json" --update-budgets \
  "$TMP/integration-shard-0.json" >"$TMP/update-a.txt" 2>&1
check "AC5a update with no prior entry succeeds" "$?"
python3 - "$TMP/b3.json" <<'EOF'
import json, sys
b = json.load(open(sys.argv[1]))
sys.exit(0 if abs(b["shards"]["0"] - 108.0) < 0.01 else 1)
EOF
check "AC5a new shard budgeted at measured x 1.2 (108.0)" "$?"

# AC5b: a measured value BELOW the budget LOWERS it (the ratchet law).
echo '{"_meta": {}, "warn_fraction": 0.9, "shards": {"0": 120.0}}' >"$TMP/b4.json"
python3 "$GATE" --budgets "$TMP/b4.json" --update-budgets \
  "$TMP/integration-shard-0.json" >"$TMP/update-b.txt" 2>&1
check "AC5b lowering update succeeds" "$?"
python3 - "$TMP/b4.json" <<'EOF'
import json, sys
b = json.load(open(sys.argv[1]))
sys.exit(0 if abs(b["shards"]["0"] - 90.0) < 0.01 else 1)
EOF
check "AC5b budget lowered to the measured wall (90.0)" "$?"

# AC5c: a measured value ABOVE the budget is REFUSED — raising requires a
# hand-edited reviewed PR.
echo '{"_meta": {}, "warn_fraction": 0.9, "shards": {"0": 60.0}}' >"$TMP/b5.json"
python3 "$GATE" --budgets "$TMP/b5.json" --update-budgets \
  "$TMP/integration-shard-0.json" >"$TMP/update-c.txt" 2>&1
check_fail "AC5c update that would RAISE is refused (exit 1)" "$?"
grep -q "REFUSED" "$TMP/update-c.txt"
check "AC5c refusal is named" "$?"
python3 - "$TMP/b5.json" <<'EOF'
import json, sys
b = json.load(open(sys.argv[1]))
sys.exit(0 if abs(b["shards"]["0"] - 60.0) < 0.01 else 1)
EOF
check "AC5c raised entry left untouched" "$?"

# ── AC6: an unbudgeted-shard breach files a "—" body, never inf ──────────
out="$TMP/summary-e.txt"
body="$TMP/issue-e.md"
python3 "$GATE" --budgets "$budgets9" --issue-body "$body" \
  "$TMP/integration-shard-9.json" >"$out" 2>&1
check_fail "AC6 unbudgeted-shard breach exits 1" "$?"
test -f "$body"
check "AC6 issue body written for the unbudgeted shard" "$?"
grep -qF "| 9 | 90.0 | — | — |" "$body"
check "AC6 body renders — budget/over cells for the unbudgeted shard" "$?"
grep -q "inf" "$body"
check_fail "AC6 body never renders the inf sentinel garbage" "$?"

# ── AC7: the slowest-tests table carries breaching shards' rows only ─────
# Shard 0 breaches (wall 90 s > budget 60 s); shard 1 fits (90 < 300) and
# runs differently-named tests, so table rows are attributable by name.
cat >"$TMP/integration-shard-1.json" <<'EOF'
{"type":"suite","suite":{"id":1,"path":"test/integration/green_a_suite_test.dart","platform":"vm"}}
{"type":"suite","suite":{"id":2,"path":"test/integration/green_b_suite_test.dart","platform":"vm"}}
{"type":"testStart","test":{"id":10,"name":"green case a","suiteID":1},"time":100}
{"type":"testDone","testID":10,"result":"success","hidden":false,"time":60100}
{"type":"testStart","test":{"id":11,"name":"green case b","suiteID":2},"time":60100}
{"type":"testDone","testID":11,"result":"success","hidden":false,"time":90100}
EOF
budgets7="$TMP/budgets7.json"
echo '{"_meta": {}, "warn_fraction": 0.9, "shards": {"0": 60.0, "1": 300.0}}' >"$budgets7"
out="$TMP/summary-f.txt"
body="$TMP/issue-f.md"
python3 "$GATE" --budgets "$budgets7" --issue-body "$body" \
  "$TMP/integration-shard-0.json" "$TMP/integration-shard-1.json" >"$out" 2>&1
check_fail "AC7 partially-breaching run exits 1" "$?"
for f in "$out" "$body"; do
  grep -q "slow case" "$f"
  check "AC7 $f carries the breaching shard's slow test" "$?"
  grep -q "green case" "$f"
  check_fail "AC7 $f keeps fitting shards' tests out of the slowest table" "$?"
done

# ── AC8: --expect scopes the did-not-run check to the invocation's own ────
# shards (gh-2777). The shared budgets file carries a sibling leg's
# entries (hostile-0) that THIS invocation never runs; with --expect the
# gate passes — the exact cross-leg false-fail that auto-filed gh-2777.
budgets8="$TMP/budgets8.json"
echo '{"_meta": {}, "warn_fraction": 0.9, "shards": {"0": 300.0, "hostile-0": 630.0}}' >"$budgets8"
out="$TMP/summary-g.txt"
body="$TMP/issue-g.md"
python3 "$GATE" --budgets "$budgets8" --issue-body "$body" \
  --expect 0 "$TMP/integration-shard-0.json" >"$out" 2>&1
check "AC8 foreign budget entry tolerated under --expect (exit 0)" "$?"
grep -q "RESULT: OK" "$out"
check "AC8 summary says OK" "$?"
test ! -f "$body"
check "AC8 no issue body when the owned shards fit" "$?"

# ── AC9: without --expect the blanket check still holds ──────────────────
out="$TMP/summary-h.txt"
python3 "$GATE" --budgets "$budgets8" "$TMP/integration-shard-0.json" \
  >"$out" 2>&1
check_fail "AC9 blanket did-not-run check survives (exit 1)" "$?"
grep -q "budgeted shard \`hostile-0\` did not run" "$out"
check "AC9 names the unrun budgeted shard" "$?"

# ── AC10: an --expect-ed shard that did not run fails loudly ─────────────
out="$TMP/summary-i.txt"
python3 "$GATE" --budgets "$budgets8" --expect 0,hostile-0 \
  "$TMP/integration-shard-0.json" >"$out" 2>&1
check_fail "AC10 expected-but-missing shard exits 1" "$?"
grep -q "budgeted shard \`hostile-0\` did not run" "$out"
check "AC10 names the expected-but-missing shard" "$?"

# ── fixtures: the gh-273 shared-file shape ────────────────────────────────
# One budgets file, TWO namespaces: the pty leg keys bare digits, the
# hostile-env leg keys hostile-N (its gate runs with --shard-prefix
# hostile-). Reports use the real artifact filenames of both legs.
budgets_shared="$TMP/budgets-shared.json"
cat >"$budgets_shared" <<'EOF'
{"_meta": {}, "warn_fraction": 0.9, "shards": {"0": 300.0, "1": 300.0, "2": 300.0, "hostile-0": 630.0, "hostile-1": 630.0, "hostile-2": 630.0, "hostile-3": 630.0}}
EOF
for s in 0 1 2; do
  make_report "$TMP/integration-shard-$s.json"
done
for s in 0 1 2 3; do
  make_report "$TMP/dart-hostile-shard-$s.json"
done

# ── AC11: the prefixed gate scopes to its own namespace ──────────────────
out="$TMP/summary-ns-hostile.txt"
python3 "$GATE" --shard-prefix hostile- --budgets "$budgets_shared" \
  "$TMP/dart-hostile-shard-0.json" "$TMP/dart-hostile-shard-1.json" \
  "$TMP/dart-hostile-shard-2.json" "$TMP/dart-hostile-shard-3.json" \
  >"$out" 2>&1
check "AC11 hostile gate on the shared file exits 0" "$?"
grep -q "RESULT: OK" "$out"
check "AC11 hostile gate summary says OK" "$?"
grep -q "did not run" "$out"
check_fail "AC11 hostile gate keeps bare-digit budgets out of the did-not-run check" "$?"
grep -qE "\| (0|1|2) \|" "$out"
check_fail "AC11 hostile gate summary never renders bare-digit shard rows" "$?"

# ── AC12: the prefixed gate still enforces its OWN namespace ─────────────
# AC12a: a budgeted hostile shard with no report still fails loudly.
budgets_missing="$TMP/budgets-ns-missing.json"
echo '{"_meta": {}, "warn_fraction": 0.9, "shards": {"hostile-0": 630.0, "hostile-9": 630.0}}' >"$budgets_missing"
out="$TMP/summary-ns-missing.txt"
python3 "$GATE" --shard-prefix hostile- --budgets "$budgets_missing" \
  "$TMP/dart-hostile-shard-0.json" >"$out" 2>&1
check_fail "AC12a prefixed gate fails on its own budgeted shard without a report" "$?"
grep -q "budgeted shard \`hostile-9\` did not run" "$out"
check "AC12a failure names the missing OWN-namespace shard" "$?"
# ...and it must name NOTHING from the other namespace (only hostile-9).
grep -qE "budgeted shard \`(0|1|2|3)\` did not run" "$out"
check_fail "AC12a prefixed gate never demands the other namespace's shards" "$?"

# AC12b: an unbudgeted hostile shard that RAN still fails (no bypass).
make_report "$TMP/dart-hostile-shard-7.json"
budgets_gap="$TMP/budgets-ns-gap.json"
echo '{"_meta": {}, "warn_fraction": 0.9, "shards": {"hostile-0": 630.0}}' >"$budgets_gap"
out="$TMP/summary-ns-gap.txt"
python3 "$GATE" --shard-prefix hostile- --budgets "$budgets_gap" \
  "$TMP/dart-hostile-shard-0.json" "$TMP/dart-hostile-shard-7.json" \
  >"$out" 2>&1
check_fail "AC12b prefixed gate fails on its own unbudgeted shard" "$?"
grep -q "shard \`hostile-7\` ran.*has no budget" "$out"
check "AC12b failure names the unbudgeted OWN-namespace shard" "$?"

# ── AC13: --update-budgets is namespace-scoped ───────────────────────────
# A hostile gate's update must ADD under its prefix and leave the pty
# namespace byte-identical — cross-leg ratchet edits are how the shared
# file rots.
budgets_x="$TMP/budgets-ns-update.json"
echo '{"_meta": {}, "warn_fraction": 0.9, "shards": {"0": 60.0}}' >"$budgets_x"
out="$TMP/update-ns.txt"
python3 "$GATE" --shard-prefix hostile- --budgets "$budgets_x" \
  --update-budgets "$TMP/dart-hostile-shard-0.json" >"$out" 2>&1
check "AC13 prefixed update succeeds" "$?"
python3 - "$budgets_x" <<'EOF'
import json, sys
b = json.load(open(sys.argv[1]))
ok = abs(b["shards"].get("hostile-0", 0) - 108.0) < 0.01 \
  and abs(b["shards"].get("0", -1) - 60.0) < 0.01 \
  and set(b["shards"]) == {"0", "hostile-0"}
sys.exit(0 if ok else 1)
EOF
check "AC13 update adds hostile-0 at measured x1.2 and leaves bare 0 untouched" "$?"

# ── AC14: a single-file report keys its stem; stems are namespace-owned ──
make_report "$TMP/integration.json"
budgets_stem="$TMP/budgets-stem.json"
echo '{"_meta": {}, "warn_fraction": 0.9, "shards": {"integration": 300.0}}' >"$budgets_stem"
out="$TMP/summary-stem.txt"
python3 "$GATE" --budgets "$budgets_stem" "$TMP/integration.json" >"$out" 2>&1
check "AC14 stem-keyed budget fits (owned by its own gate)" "$?"
grep -q "RESULT: OK" "$out"
check "AC14 stem-keyed green run says OK" "$?"
out="$TMP/summary-stem-hostile.txt"
python3 "$GATE" --shard-prefix hostile- --budgets "$budgets_stem" \
  "$TMP/dart-hostile-shard-0.json" >"$out" 2>&1
check_fail "AC14 prefixed gate refuses a foreign stem-keyed shard (exit 1)" "$?"
grep -q "hostile-0.*has no budget" "$out"
check "AC14 prefixed gate demands its own budget for the foreign-stem file" "$?"

# ── AC15: --expect and --shard-prefix together are refused ───────────────
# The gh-2777 + gh-278 union allows ONE scoping per invocation: a call
# carrying both is config drift and must fail loudly, never silently
# prefer one of the two scopes.
out="$TMP/summary-both-scopes.txt"
python3 "$GATE" --expect 0 --shard-prefix hostile- --budgets "$budgets_shared" \
  "$TMP/dart-hostile-shard-0.json" >"$out" 2>&1
check_fail "AC15 both scoping flags together exit 1" "$?"
grep -q "mutually exclusive" "$out"
check "AC15 the refusal names the mutual exclusion" "$?"

echo
if [ "$fails" = "0" ]; then
  echo "PASS: duration budget gate self-test"
  exit 0
fi
echo "FAIL: $fails assertion(s) failed"
exit 1
