---
type: ci
scope: release
issue: 2842
---

- ci(release): `release_tag_mint.sh` now EXECUTES its own RED-train
  prescription — on the same-sha "train is RED" refusal it arms
  `gh run rerun --failed` on the newest failed push run (recovery rides the
  existing train, never a second tag; nothing is cancelled, gh-1903), watches
  it bounded (`RELEASE_TRAIN_RECOVERY_TRIES` × `RELEASE_TRAIN_RECOVERY_SLEEP`),
  then re-judges: green mints, still-red/in-flight refuse with the recovery
  outcome recorded. Closes the quiet-main deadlock where every publishing leg
  re-failed at the refusal daily until a human reran the train (gh-2842/
  gh-2843, the v1.0.914 incident).
