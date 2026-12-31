#!/usr/bin/env python3
"""gh-2463 — changelog entries guard.

The changelog merge surface is PER-ENTRY FILES now
(`changelog/entries/<issue-or-pr>-<slug>.md`, YAML frontmatter + 1–3
user-facing bullets; conventions: docs/agents/commits-releases.md). The
shared-file habit this card retired must not creep back, and every PR must
document its user-facing change:

  1. HARD (every event): archive history is immutable — MODIFYING or
     DELETING CHANGELOG_ARCHIVE.md or changelog/archive/** fails
     (ADDITIONS are the migration/housekeeping path). CHANGELOG.md is a
     GLOBAL AGGREGATION ARTIFACT of changelog/entries/* — committing it
     on a feature branch goes stale after every sibling merge (gh-2894:
     updatePullRequestBranch folds the sibling's entry file in cleanly,
     leaving the committed CHANGELOG.md missing its bullet), so ordinary
     feature/bug PRs are HARD-BANNED from touching it with the fix hint
     `git checkout origin/main -- CHANGELOG.md`. The `changelog-regen`
     label / `--allow-changelog-regen` flag keeps the release-time path:
     the edit must be byte-identical to what scripts/gen_changelog.dart
     --write-changelog produces from the same entries+archive inputs
     (verified in a temp dir; the checkout is never mutated) — a hand
     wording still fails. WITHOUT PR context (push/dispatch arms see no
     labels) the ban DEGRADES to that byte-equality check so a merged
     changelog-regen PR landing CHANGELOG.md on main never false-reds a
     push run (same fail-safe direction as the no-changelog waiver).
  2. ENTRY REQUIREMENT: the diff must ADD at least one
     changelog/entries/*.md file. On pull_request events the `no-changelog`
     label waives this (meta/CI/test-only changes). WITHOUT PR label
     context (push/validation-dispatch arms) the requirement degrades to a
     ::warning:: — the pull_request run is the hard gate; a dispatch must
     never false-red for a label it cannot see (same fail-safe direction as
     the #1267 classifier: over-notify, never silently pass a PR arm).
  3. An EMPTY diff passes (main pushes diff to nothing via merge-base).

Usage:
  python3 scripts/check_changelog_entry.py [--base REF] [--head REF]
      [--labels CSV] [--pr-context true|false] [--self-test]
  BASE_REF/HEAD_REF env vars are honored (ci.yml wiring); the base falls
  back to merge-base(origin/main, HEAD) so push/dispatch arms diff the
  actually-landed changes.
"""
import argparse
import os
import re
import shutil
import subprocess
import sys
import tempfile

ENTRY_RE = re.compile(r"^changelog/entries/\d+-[a-z0-9-]+\.md$")
FORBIDDEN = ("CHANGELOG.md", "CHANGELOG_ARCHIVE.md")
FORBIDDEN_PREFIX = "changelog/archive/"
NO_CHANGELOG_LABEL = "no-changelog"
CHANGELOG_REGEN_LABEL = "changelog-regen"


def _diff_files(repo: str, base: str, head: str) -> list:
    out = subprocess.run(
        ["git", "diff", "--name-status", base, head],
        cwd=repo, capture_output=True, text=True, check=True,
    ).stdout
    files = []
    for line in out.splitlines():
        parts = line.split("\t")
        if len(parts) < 2:
            continue
        status = parts[0][0]  # A / M / D / R / C...
        if status in ("R", "C"):
            # A rename copies+deletes: model it as a deletion of the source
            # (immutability checks) and an addition of the destination.
            if len(parts) >= 3:
                files.append(("D", parts[1]))
                files.append(("A", parts[2]))
            continue
        files.append((status, parts[1]))
    return files


def _gen_in_tmp(repo: str):
    """Run scripts/gen_changelog.dart --write-changelog in a TEMP dir seeded
    with the checkout's changelog/entries + changelog/archive inputs (the
    checkout is never mutated). Returns (rc, stdout, stderr, made_bytes)
    where made_bytes is the generated CHANGELOG.md (None when the generator
    did not write one), or None when dart is unavailable (skip with a
    warning — the ci.yml static job runs the generator)."""
    dart = shutil.which("dart")
    if dart is None:
        print("::warning::dart not on PATH — skipping the changelog "
              "generator dry-run (the ci.yml static job runs it)")
        return None
    tmp = tempfile.mkdtemp(prefix="cl-regen-")
    try:
        for sub in ("changelog/entries", "changelog/archive"):
            src = os.path.join(repo, sub)
            if os.path.isdir(src):
                shutil.copytree(src, os.path.join(tmp, sub))
        gen = subprocess.run(
            [dart, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "gen_changelog.dart"), "--write-changelog"],
            cwd=tmp, capture_output=True, text=True,
        )
        made = None
        out = os.path.join(tmp, "CHANGELOG.md")
        if os.path.exists(out):
            made = open(out, "rb").read()
        return gen.returncode, gen.stdout, gen.stderr, made
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def _regenerated_equals(repo: str) -> bool | None:
    """True when the worktree CHANGELOG.md is byte-identical to what
    scripts/gen_changelog.dart --write-changelog produces from the same
    entries+archive inputs (run in a TEMP dir — the checkout is never
    mutated). None when dart is unavailable (skip with a warning)."""
    res = _gen_in_tmp(repo)
    if res is None:
        return None
    rc, out, err, made = res
    if rc != 0 or made is None:
        print(f"::error::changelog regeneration failed — the committed "
              f"CHANGELOG.md cannot be generator-made\n{out}{err}")
        return False
    cl = os.path.join(repo, "CHANGELOG.md")
    if not os.path.exists(cl):
        return False  # a DELETED CHANGELOG.md is never generator-made
    have = open(cl, "rb").read()
    return made == have


def _entries_compile(repo: str) -> bool | None:
    """gh-2894 AC3 dry-run: a PR that adds or EDITS changelog/entries/*.md
    must compile cleanly through the generator (frontmatter schema,
    filename convention, non-empty body) — proven in the temp dir, WITHOUT
    committing CHANGELOG.md anywhere, so a broken entry reds the PR instead
    of the release train. None when dart is unavailable (warn + skip; the
    hard bans above never need dart)."""
    res = _gen_in_tmp(repo)
    if res is None:
        return None
    rc, out, err = res[0], res[1], res[2]
    if rc != 0:
        print("::error::changelog entries do not compile through "
              "gen_changelog.dart (gh-2894 dry-run in a temp dir — a "
              "broken entry must red the PR, not the release train):\n"
              f"{out}{err}")
        return False
    return True


def check(repo: str, base: str | None, head: str | None, labels: str,
          pr_context: bool, allow_regen: bool = False) -> int:
    if not base:
        base = os.environ.get("BASE_REF", "")
    if not head:
        head = os.environ.get("HEAD_REF", "")
    if not head:
        head = subprocess.run(
            ["git", "rev-parse", "HEAD"], cwd=repo,
            capture_output=True, text=True, check=True,
        ).stdout.strip()
    if not base:
        merged = subprocess.run(
            ["git", "merge-base", "origin/main", head], cwd=repo,
            capture_output=True, text=True,
        )
        base = merged.stdout.strip() if merged.returncode == 0 else head

    files = _diff_files(repo, base, head)
    if not files:
        print("changelog entries guard: empty diff — nothing to check")
        return 0

    label_set = {x.strip() for x in labels.split(",") if x.strip()}
    regen_allowed = allow_regen or CHANGELOG_REGEN_LABEL in label_set

    failures = []
    changelog_touched = False
    entries_touched = False
    for status, path in files:
        if path == "CHANGELOG.md":
            changelog_touched = True
            continue  # legitimacy decided by the CHANGELOG.md rule below
        if path == "CHANGELOG_ARCHIVE.md" or path.startswith(FORBIDDEN_PREFIX):
            if status != "A":
                failures.append(
                    f"forbidden changelog history rewrite ({status} {path}): "
                    "archive files are immutable — history is corrected by "
                    "ADDING a new file, never editing the existing one "
                    "(gh-2463)"
                )
        if ENTRY_RE.match(path) and status in ("A", "M"):
            entries_touched = True
    if failures:
        print("changelog entries guard: FAILED\n")
        for f in failures:
            print(f"::error::{f}")
        return 1

    if changelog_touched:
        if regen_allowed:
            # Escape hatch (gh-2894): release-time regeneration keeps the
            # gh-2463 byte-equality verification — the edit is legitimate
            # iff the committed bytes equal what the generator produces
            # from the same entries+archive; any hand wording fails.
            same = _regenerated_equals(repo)
            if same is False:
                print("::error::CHANGELOG.md was hand-edited — it must be "
                      "the exact output of `dart scripts/gen_changelog.dart "
                      "--write-changelog` (gh-2463); regenerate instead")
                return 1
            if same:
                print("CHANGELOG.md matches the regenerated output "
                      "(generator-made edit)")
        elif pr_context:
            # gh-2894 hard ban: CHANGELOG.md aggregates the UNION of
            # changelog/entries/* — a generator-exact copy committed on a
            # feature branch goes stale after every sibling merge
            # (updatePullRequestBranch folds the sibling's entry file in
            # cleanly), so the only safe branch content is origin/main's.
            print("::error::Do NOT commit CHANGELOG.md on feature/bug PRs "
                  "— add only changelog/entries/<id>-<slug>.md (committing "
                  "CHANGELOG.md breaks every silent main refresh when "
                  "sibling PRs add entries). Run: git checkout origin/main "
                  "-- CHANGELOG.md (gh-2894; the changelog-regen label or "
                  "--allow-changelog-regen flag keeps the release-time "
                  "regeneration path)")
            return 1
        else:
            # gh-2894 E3: push/dispatch arms see no PR labels, so a merged
            # changelog-regen PR legitimately lands a generator-exact
            # CHANGELOG.md on main — degrade to the byte-equality check
            # (over-notify, never false-red a label-less event); a hand
            # wording still fails everywhere.
            same = _regenerated_equals(repo)
            if same is False:
                print("::error::CHANGELOG.md was hand-edited — it must be "
                      "the exact output of `dart scripts/gen_changelog.dart "
                      "--write-changelog` (gh-2463); regenerate instead")
                return 1
            if same:
                print("CHANGELOG.md matches the regenerated output "
                      "(generator-made edit)")

    if entries_touched:
        # gh-2894 AC3: entries added/edited on this PR must compile cleanly
        # through the generator (temp-dir dry-run — CHANGELOG.md is never
        # written into the branch). None (dart missing) degrades to the
        # ::warning:: above; the bans stay hard.
        if _entries_compile(repo) is False:
            return 1

    added_entries = [
        p for s, p in files if s == "A" and ENTRY_RE.match(p)
    ]
    if added_entries:
        for p in sorted(added_entries):
            print(f"changelog entry added: {p}")
        print("changelog entries guard: ok")
        return 0

    label_set = {x.strip() for x in labels.split(",") if x.strip()}
    if pr_context and NO_CHANGELOG_LABEL in label_set:
        print(f"changelog entries guard: ok ('{NO_CHANGELOG_LABEL}' label)")
        return 0
    msg = (
        "no changelog/entries/<issue-or-pr>-<slug>.md file ADDED — every PR "
        "documents its user-facing change in its OWN entry file "
        "(frontmatter type/scope/issue + 1-3 bullet lines); pure meta/CI/"
        "test changes take the 'no-changelog' label"
    )
    if pr_context:
        print(f"::error::{msg}")
        return 1
    print(f"::warning::{msg} (no PR label context on this event — the "
          "pull_request run is the hard gate)")
    return 0


def self_test() -> int:
    """Fixture repo per case: green paths + every red path."""
    def git(repo, *args):
        return subprocess.run(
            ["git", "-c", "user.email=t@t", "-c", "user.name=t", *args],
            cwd=repo, capture_output=True, text=True,
        )

    def fixture(name):
        repo = os.path.join(tempfile.mkdtemp(prefix="cl-guard-"), name)
        os.makedirs(repo)
        git(repo, "init", "-q", "-b", "main")
        with open(os.path.join(repo, "CHANGELOG.md"), "w") as fh:
            fh.write("# Changelog\n")
        with open(os.path.join(repo, "README.md"), "w") as fh:
            fh.write("# t\n")
        git(repo, "add", "-A")
        git(repo, "commit", "-qm", "init")
        return repo

    def entry(repo, name):
        d = os.path.join(repo, "changelog", "entries")
        os.makedirs(d, exist_ok=True)
        with open(os.path.join(d, name), "w") as fh:
            fh.write("---\ntype: fix\nissue: %s\n---\n\n- bullet\n"
                     % name.split("-")[0])

    def run(repo, pr_context="true", labels="", extra=()):
        return subprocess.run(
            [sys.executable, os.path.abspath(__file__),
             "--base", "HEAD~1", "--head", "HEAD",
             "--pr-context", pr_context, "--labels", labels, *extra],
            cwd=repo, capture_output=True, text=True,
        )

    cases = []

    r = run((lambda repo: (
        entry(repo, "100-fix.md"), git(repo, "add", "-A"),
        git(repo, "commit", "-qm", "x"), repo)[3])(
        fixture("entry-added")))
    cases.append(("entry added passes", r, 0))

    def edit_changelog(repo):
        entry(repo, "101-fix.md")
        with open(os.path.join(repo, "CHANGELOG.md"), "w") as fh:
            fh.write("# hand\n")
        git(repo, "add", "-A")
        git(repo, "commit", "-qm", "x")
        return repo
    r = run(edit_changelog(fixture("changelog-edit")))
    cases.append(("CHANGELOG.md hand edit fails", r, 1))

    def generator_rewrite(repo):
        entry(repo, "102-fix.md")
        subprocess.run(
            ["dart", os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                  "gen_changelog.dart"), "--write-changelog"],
            cwd=repo, capture_output=True, text=True, check=True,
        )
        git(repo, "add", "-A")
        git(repo, "commit", "-qm", "x")
        return repo
    # gh-2894: the ordinary-PR rule is a HARD BAN now — even a generator-
    # exact CHANGELOG.md fails (it is a global aggregation artifact that
    # goes stale after every sibling merge).
    r = run(generator_rewrite(fixture("generator-rewrite")))
    cases.append(("generator-made CHANGELOG.md edit hard-banned (gh-2894)",
                  r, 1))
    r = run(generator_rewrite(fixture("regen-labeled")),
            labels=CHANGELOG_REGEN_LABEL)
    cases.append(("changelog-regen label keeps byte-equality", r, 0))
    r = run(generator_rewrite(fixture("regen-flag")),
            extra=("--allow-changelog-regen",))
    cases.append(("--allow-changelog-regen flag keeps byte-equality", r, 0))

    def bad_entry(repo):
        d = os.path.join(repo, "changelog", "entries")
        os.makedirs(d, exist_ok=True)
        with open(os.path.join(d, "2899-bad.md"), "w") as fh:
            fh.write("---\ntype: bogus\nissue: 2899\n---\n\n- x\n")
        git(repo, "add", "-A")
        git(repo, "commit", "-qm", "x")
        return repo
    if shutil.which("dart") is not None:
        # gh-2894 AC3: a malformed entry (CHANGELOG.md untouched) reds the
        # PR via the temp-dir generator dry-run. Needs dart; without it the
        # dry-run degrades to a ::warning:: (E2) and this case passes.
        r = run(bad_entry(fixture("bad-entry")))
        cases.append(("malformed entry fails the dry-run (gh-2894)", r, 1))

    def add_archive(repo):
        entry(repo, "103-fix.md")
        d = os.path.join(repo, "changelog", "archive")
        os.makedirs(d, exist_ok=True)
        with open(os.path.join(d, "1.0.551.md"), "w") as fh:
            fh.write("## 1.0.551\n")
        git(repo, "add", "-A")
        git(repo, "commit", "-qm", "x")
        return repo
    r = run(add_archive(fixture("archive-add")))
    cases.append(("archive addition (migration) passes", r, 0))

    def edit_archive(repo):
        d = os.path.join(repo, "changelog", "archive")
        os.makedirs(d)
        with open(os.path.join(d, "1.0.551.md"), "w") as fh:
            fh.write("## 1.0.551\n")
        git(repo, "add", "-A")
        git(repo, "commit", "-qm", "seed")
        with open(os.path.join(d, "1.0.551.md"), "w") as fh:
            fh.write("## 1.0.551\n\n- tampered\n")
        git(repo, "add", "-A")
        git(repo, "commit", "-qm", "x")
        return repo
    r = run(edit_archive(fixture("archive-edit")))
    cases.append(("archive history rewrite fails", r, 1))

    def code_only(repo):
        with open(os.path.join(repo, "lib.dart"), "w") as fh:
            fh.write("void f() {}\n")
        git(repo, "add", "-A")
        git(repo, "commit", "-qm", "x")
        return repo
    r = run(code_only(fixture("no-entry")))
    cases.append(("no entry fails on PR", r, 1))

    r = run(code_only(fixture("labeled")), labels=NO_CHANGELOG_LABEL)
    cases.append(("no-changelog label passes", r, 0))

    r = run(code_only(fixture("wrong-label")), labels="some-other")
    cases.append(("unrelated label fails", r, 1))

    r = run(code_only(fixture("dispatch")), pr_context="false")
    cases.append(("dispatch arm warns, passes", r, 0))

    repo = fixture("empty-diff")
    git(repo, "commit", "--allow-empty", "-qm", "second")
    r = run(repo, pr_context="false")
    cases.append(("empty diff passes", r, 0))

    for name, r, want in cases:
        if r.returncode != want:
            print(f"self-test: {name} FAILED (rc={r.returncode}, "
                  f"want {want})\n{r.stdout}{r.stderr}")
            return 1
    print("self-test: PASS (entry ok, CHANGELOG.md hard ban + regen hatch, "
          "forbidden edits red, label waiver, dispatch warn-only, empty "
          "diff)")
    return 0


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--base", help="base ref (default BASE_REF / merge-base)")
    ap.add_argument("--head", help="head ref (default HEAD_REF / HEAD)")
    ap.add_argument("--labels", default=os.environ.get("CHANGELOG_LABELS", ""),
                    help="comma-separated PR labels")
    ap.add_argument("--pr-context",
                    default=os.environ.get("CHANGELOG_PR_CONTEXT", "false"),
                    help="true on pull_request events (label waiver active)")
    ap.add_argument("--allow-changelog-regen", action="store_true",
                    help="keep the gh-2463 byte-equality path for a touched "
                         "CHANGELOG.md (same as the changelog-regen label)")
    ap.add_argument("--self-test", action="store_true")
    args = ap.parse_args()
    if args.self_test:
        return self_test()
    return check(os.getcwd(), args.base, args.head, args.labels,
                 args.pr_context.strip().lower() == "true",
                 allow_regen=args.allow_changelog_regen)


if __name__ == "__main__":
    sys.exit(main())
