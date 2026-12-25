# gh-2827 — plan

## Tasks

- T1 [x] RED: guard test `test/build_macos_dmg_resource_busy_guard_test.dart`
  - what: parse `.github/workflows/build-macos.yml`; AC1 sandboxed "Package as DMG" step must (a) detach stale `Fa $VERSION`/`Fa $VERSION (no sandbox)` volumes BEFORE the first `hdiutil create`, (b) wrap `hdiutil create` in a bounded retry loop (≥3 attempts, backoff), (c) dump machine diagnostics (`mount`/`hdiutil info`/`df`) before exiting non-zero; AC2 the no-sandbox `hdiutil create` site carries the same three protections; AC3 both sites keep `-ov` + `UDRW` + staging layout untouched (no behavior drift).
  - verify: `dart test test/build_macos_dmg_resource_busy_guard_test.dart` → FAILS on current workflow (RED: no cleanup/retry/diagnostics present at either site).

- T2 [x] GREEN: harden the sandboxed "Package as DMG" step
  - what: in the step at `.github/workflows/build-macos.yml` (~line 817): add stale-volume detach + attached tmp-image detach before the first create; wrap `hdiutil create` in the 5-attempt backoff loop (codesign idiom); add diagnostics dump before final `exit 1`.
  - verify: `dart test test/build_macos_dmg_resource_busy_guard_test.dart` → AC1 PASSES.

- T3 [x] GREEN: harden the no-sandbox DMG site
  - what: same cleanup+retry+diagnostics around the no-sandbox `hdiutil create` (~line 1216, runs with cwd `flutter_app/` — keep paths cwd-safe).
  - verify: `dart test test/build_macos_dmg_resource_busy_guard_test.dart` → AC2 PASSES.

- T4 [x] REGRESSION CHECK: existing CI guard tests stay green
  - what: the workflow edit must not break the other pinned invariants (matrix serialization, SPM lane, keychain, ASC collision, path-triggered legs…).
  - verify: `dart test test/ci_macos_keychain_serialization_guard_test.dart test/build_macos_spm_lane_guard_test.dart test/build_macos_asc_collision_guard_test.dart test/build_macos_config_pass_retry_test.dart test/macos_min_platform_gate_test.dart` → all PASS.

- T5 [ ] FULL SUITE on final revision
  - what: repo full gate = `dart test` (deterministic-only suite) after ALL edits are frozen.
  - verify: `dart test` exits 0 (background run; failures triaged — only ones caused by this change block).

- T6 [x] Wrap-up artifacts
  - what: changelog entry `changelog/entries/gh-2827-macos-dmg-resource-busy.md`; finalize `outputs/gh-2827/rca.md`; `outputs/gh-2827/response.md` (PR description, ≤20 lines, GFM); commits as ai.teammate with `type(scope)` subjects; plan snapshots committed per task.
  - verify: `git log origin/main..HEAD --oneline` shows plan+fix commits; changelog entry exists; response.md present.

## Decisions

- Fix lives INLINE in both `run:` blocks (no new scripts/ file): the no-sandbox site runs with `cwd=flutter_app/` where a repo-root-relative helper path would break; every neighboring mechanism (codesign retry loop, entitlements surgery) is inline in the same file. Matches existing codebase pattern.
- Cleanup is two passes parsed defensively: (1) `mount` -> `/Volumes/Fa ...` (metadata group stripped from line END so the `(no sandbox)` volname and `" 1"`-suffixed duplicates survive), (2) `hdiutil info -plist` -> dev entries of images whose backing file is a workspace `tmp-fa*.dmg` (covers `-nomount` attaches); `plistlib.loads(...read())` because `load()` seeks and pipes are not seekable; both pipelines end in `|| true` so a broken `hdiutil info` can never kill the step under `set -euo pipefail`; detach with `-force` (a stale leg-killed image never detaches cleanly).
- Retry shape mirrors the codesign loop directly above the create site: attempts 1..5, sleep `attempt*30` — one idiom per file, already reviewed/accepted in this repo (gh-1865 lineage).
- Proactive cleanup runs BEFORE the first attempt too (not only between retries): the observed failure had the blocking state BEFORE the job started.
- No change to `prune_flutter_assets` call, staging layout, `-ov`, `UDRW`, convert step, ZIP/manifest outputs — the packaging contract stays byte-identical.

## Open questions

- Exact identity of the blocking host object on fa-m5 (stale volume vs wedged diskimages-helper vs pending external cause) is NOT observable from this environment (no SSH to the self-hosted host; web search unavailable in the sandbox). Workaround: the fix removes both known EBUSY holder classes proactively, retries transients, and dumps `mount` + `hdiutil info` + `df` on final failure — if a fourth class exists, the next failure log names it precisely instead of failing blind.
- x86_64 job of run 51737871039 was still mid-build while planning — its DMG outcome (transient vs persistent confirmation) gets folded into the RCA once the job completes.
