#!/usr/bin/env python3
"""Offline regression tests for duration_budget_tracker.py.

The fake gh is stateful: create/comment/reopen/close mutate the same fixture
that later invocations read, so these tests exercise the real CLI boundary
without network access or a GitHub token.
"""

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

HERE = Path(__file__).resolve().parent
TRACKER = HERE / "duration_budget_tracker.py"

FAKE_GH = r'''#!/usr/bin/env python3
import json
import os
from pathlib import Path
import sys

args = sys.argv[1:]
state_path = Path(os.environ["FAKE_GH_STATE"])
log_path = Path(os.environ["FAKE_GH_LOG"])
with log_path.open("a", encoding="utf-8") as f:
    f.write(json.dumps(args) + "\n")


def flag(name, default=None):
    return args[args.index(name) + 1] if name in args else default


def load():
    return json.loads(state_path.read_text(encoding="utf-8"))


def save(state):
    state_path.write_text(json.dumps(state), encoding="utf-8")


def find(state, number):
    for bucket in ("open", "closed"):
        for issue in state[bucket]:
            if issue["number"] == number:
                return bucket, issue
    raise SystemExit(f"unknown issue {number}")


def body_from_args():
    if "--body-file" in args:
        return Path(flag("--body-file")).read_text(encoding="utf-8")
    return flag("--body", "")


if args[:2] == ["label", "create"]:
    print("duration-budget")
elif args[:2] == ["issue", "list"]:
    state = load()
    rows = [i for i in state[flag("--state")]
            if i.get("label", "duration-budget") == flag("--label")]
    print(json.dumps([{"number": i["number"], "url": i["url"]} for i in rows]))
elif args[:2] == ["issue", "create"]:
    state = load()
    number = state["next"]
    state["next"] += 1
    issue = {
        "number": number,
        "title": flag("--title"),
        "label": flag("--label"),
        "url": f"https://github.com/o/r/issues/{number}",
        "body": body_from_args(),
        "comments": [],
    }
    state["open"].append(issue)
    save(state)
    print(issue["url"])
elif args[:2] == ["issue", "comment"]:
    state = load()
    _, issue = find(state, int(flag("comment")))
    issue["comments"].append(body_from_args())
    save(state)
elif args[:2] == ["issue", "reopen"]:
    state = load()
    bucket, issue = find(state, int(flag("reopen")))
    assert bucket == "closed"
    state["closed"].remove(issue)
    state["open"].append(issue)
    save(state)
elif args[:2] == ["issue", "close"]:
    state = load()
    bucket, issue = find(state, int(flag("close")))
    assert bucket == "open"
    state["open"].remove(issue)
    state["closed"].append(issue)
    save(state)
elif args[:2] == ["pr", "list"]:
    print(json.dumps(load()["prs"]))
else:
    raise SystemExit(f"unexpected gh call: {args}")
'''


class DurationBudgetTrackerSelfTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        root = Path(self.tmp.name)
        self.state_path = root / "state.json"
        self.log_path = root / "calls.log"
        self.body_path = root / "breach.md"
        self.body_path.write_text("measured 110 > budget 100\n", encoding="utf-8")
        bin_dir = root / "bin"
        bin_dir.mkdir()
        gh = bin_dir / "gh"
        gh.write_text(FAKE_GH, encoding="utf-8")
        gh.chmod(0o755)
        self.env = os.environ.copy()
        self.env["PATH"] = f"{bin_dir}:{self.env['PATH']}"
        self.env["FAKE_GH_STATE"] = str(self.state_path)
        self.env["FAKE_GH_LOG"] = str(self.log_path)
        self.reset()

    def tearDown(self):
        self.tmp.cleanup()

    def reset(self, open_issues=(), closed_issues=(), prs=()):
        self.state_path.write_text(json.dumps({
            "next": 100,
            "open": list(open_issues),
            "closed": list(closed_issues),
            "prs": list(prs),
        }), encoding="utf-8")
        self.log_path.write_text("", encoding="utf-8")

    @staticmethod
    def issue(number):
        return {
            "number": number,
            "title": "[ENH] PTY/CLI shard duration budget breach (auto-filed)",
            "label": "duration-budget",
            "url": f"https://github.com/o/r/issues/{number}",
            "body": "original breach",
            "comments": [],
        }

    def state(self):
        return json.loads(self.state_path.read_text(encoding="utf-8"))

    def calls(self, verb=None):
        rows = [json.loads(line) for line in
                self.log_path.read_text(encoding="utf-8").splitlines()]
        if verb == "create":
            return [r for r in rows if r[:2] == ["issue", "create"]]
        return rows if verb is None else [r for r in rows if verb in r]

    def run_tracker(self, command, ref="main", run_url="", label=None,
                    title=None):
        args = [sys.executable, str(TRACKER), command,
                "--repo", "o/r", "--ref", ref]
        if label is not None:
            args += ["--label", label]
        if title is not None:
            args += ["--title", title]
        if command == "file":
            args += ["--body", str(self.body_path)]
        else:
            args += ["--run-url", run_url or "https://ci.example/run/1"]
        return subprocess.run(args, env=self.env, text=True,
                              capture_output=True, check=False)

    def test_non_main_runs_never_mutate_global_trackers(self):
        self.reset(open_issues=[self.issue(42)])
        for command in ("file", "close"):
            with self.subTest(command=command):
                result = self.run_tracker(command, ref="ai/gh-2773")
                self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.calls(), [])
        self.assertEqual([i["number"] for i in self.state()["open"]], [42])

    def test_first_breach_creates_once_then_comments_same_issue(self):
        for _ in range(2):
            result = self.run_tracker("file")
            self.assertEqual(result.returncode, 0, result.stderr)
        state = self.state()
        self.assertEqual([i["number"] for i in state["open"]], [100])
        self.assertEqual(len(self.calls("create")), 1)
        self.assertEqual(len(self.calls("comment")), 1)
        self.assertIn("measured 110", state["open"][0]["body"])
        self.assertEqual(state["open"][0]["comments"],
                         ["measured 110 > budget 100\n"])

    def test_latest_closed_tracker_is_reopened_not_duplicated(self):
        self.reset(closed_issues=[self.issue(10), self.issue(11)])
        result = self.run_tracker("file")
        self.assertEqual(result.returncode, 0, result.stderr)
        state = self.state()
        self.assertEqual([i["number"] for i in state["open"]], [11])
        self.assertEqual([i["number"] for i in state["closed"]], [10])
        self.assertEqual(self.calls("create"), [])
        self.assertEqual(len(self.calls("reopen")), 1)
        self.assertEqual(state["open"][0]["comments"],
                         ["measured 110 > budget 100\n"])

    def test_green_main_closes_tracker_without_an_open_fix_pr(self):
        self.reset(open_issues=[self.issue(42)])
        result = self.run_tracker("close", run_url="https://ci.example/run/green")
        self.assertEqual(result.returncode, 0, result.stderr)
        state = self.state()
        self.assertEqual(state["open"], [])
        self.assertEqual(state["closed"][0]["number"], 42)
        self.assertIn("https://ci.example/run/green",
                      state["closed"][0]["comments"][-1])

    def test_open_closes_pr_keeps_tracker_open_on_green_main(self):
        self.reset(open_issues=[self.issue(42)], prs=[{
            "number": 2779,
            "title": "optimization",
            "headRefName": "feature/optimization",
            "body": "Closes #42\nDevelopment changes.",
        }])
        result = self.run_tracker("close")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.state()["open"][0]["number"], 42)
        self.assertEqual(self.calls("close"), [])
        self.assertEqual(self.calls("comment"), [])
        self.assertIn("open fix PR", result.stdout)

    def test_factory_branch_name_also_blocks_premature_close(self):
        self.reset(open_issues=[self.issue(42)], prs=[{
            "number": 2779,
            "title": "gh-42 optimization",
            "headRefName": "ai/gh-42",
            "body": "Development changes.",
        }])
        result = self.run_tracker("close")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.state()["open"][0]["number"], 42)
        self.assertEqual(self.calls("close"), [])

    def test_unrelated_pr_does_not_block_close(self):
        self.reset(open_issues=[self.issue(42)], prs=[{
            "number": 9,
            "title": "gh-999 another fix",
            "headRefName": "ai/gh-999",
            "body": "Closes #999",
        }])
        result = self.run_tracker("close")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.state()["closed"][0]["number"], 42)

    def test_hostile_label_has_its_own_canonical_tracker(self):
        self.reset(open_issues=[self.issue(42)])
        result = self.run_tracker(
            "file",
            label="duration-budget-hostile",
            title="[ENH] Hostile shard duration budget breach (auto-filed)",
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        state = self.state()
        self.assertEqual([i["number"] for i in state["open"]], [42, 100])
        self.assertEqual(state["open"][1]["label"], "duration-budget-hostile")
        self.assertEqual(
            state["open"][1]["title"],
            "[ENH] Hostile shard duration budget breach (auto-filed)",
        )
        self.assertEqual(state["open"][0]["comments"], [])

    def test_workflow_routes_both_outcomes_through_the_guarded_tracker(self):
        workflow = (HERE.parent / ".github/workflows/ci.yml").read_text(
            encoding="utf-8",
        )
        self.assertEqual(
            workflow.count("python3 scripts/duration_budget_tracker.py file"), 2,
        )
        self.assertEqual(
            workflow.count("python3 scripts/duration_budget_tracker.py close"), 2,
        )
        self.assertIn("--label duration-budget-hostile", workflow)
        self.assertIn("--label duration-budget \\", workflow)
        self.assertGreaterEqual(workflow.count("pull-requests: read"), 2)
        self.assertIn(
            '--repo "$GITHUB_REPOSITORY" --ref "$GITHUB_REF_NAME"', workflow,
        )
        self.assertIn(
            "run: python3 scripts/duration_budget_tracker_selftest.py", workflow,
        )
        self.assertNotIn(
            "existing=$(gh issue list --state open --label duration-budget",
            workflow,
        )


if __name__ == "__main__":
    unittest.main(verbosity=2)
