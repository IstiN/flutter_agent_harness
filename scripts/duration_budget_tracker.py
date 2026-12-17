#!/usr/bin/env python3
"""Own the duration-budget issue lifecycle without validation-run churn.

Only the `main` ref may mutate the repository-global tracker. SM validation
runs happen on `ai/gh-*` refs: a red validation must not mint a global issue,
and a green validation must not close one belonging to main.

A red main run updates the open canonical issue, or reopens the latest closed
one instead of minting a duplicate. A green main run closes it only when no
open PR links itself to that issue; the fix must merge before the green run
is accepted as closure proof.

Pure stdlib; every GitHub operation goes through the `gh` CLI so the fixture
self-test can exercise the real command boundary without network access.
"""

import argparse
import json
from pathlib import Path
import re
import subprocess
import sys

LABEL = "duration-budget"
TITLE = "[ENH] PTY/CLI shard duration budget breach (auto-filed)"


def gh(*args: str) -> str:
    """Run gh and return stdout, raising with its command line on failure."""
    result = subprocess.run(
        ["gh", *args], capture_output=True, text=True, check=False,
    )
    if result.returncode:
        sys.stderr.write(result.stderr)
        raise RuntimeError(
            f"gh {' '.join(args)} failed with exit {result.returncode}",
        )
    return result.stdout


def issues(repo: str, state: str, label: str) -> list[dict]:
    out = gh(
        "issue", "list", "--repo", repo, "--state", state,
        "--label", label, "--json", "number,url", "--limit", "100",
    )
    return json.loads(out)


def linked_open_prs(repo: str, issue_number: int) -> list[int]:
    """Open PRs that explicitly close or carry the factory key for an issue."""
    out = gh(
        "pr", "list", "--repo", repo, "--state", "open", "--limit", "100",
        "--json", "number,title,body,headRefName",
    )
    number = str(issue_number)
    closing = re.compile(
        rf"(?i)\b(?:closes?|fixes|resolves?)\s+#{re.escape(number)}\b",
    )
    factory_key = re.compile(rf"(?i)\bgh-{re.escape(number)}\b")
    linked = []
    for pr in json.loads(out):
        body = pr.get("body") or ""
        identity = f"{pr.get('title') or ''}\n{pr.get('headRefName') or ''}"
        if closing.search(body) or factory_key.search(identity):
            linked.append(int(pr["number"]))
    return linked


def file_issue(repo: str, body_path: str, label: str, title: str) -> None:
    """Create/comment/reopen the canonical tracker for a red main run."""
    gh(
        "label", "create", label, "--force",
        "--description", "Shard over its duration budget (gh-1300)",
        "--color", "D93F0B", "--repo", repo,
    )
    open_issues = issues(repo, "open", label)
    if open_issues:
        number = max(int(i["number"]) for i in open_issues)
    else:
        closed_issues = issues(repo, "closed", label)
        if closed_issues:
            number = max(int(i["number"]) for i in closed_issues)
            gh("issue", "reopen", str(number), "--repo", repo)
        else:
            out = gh(
                "issue", "create", "--repo", repo, "--title", title,
                "--label", label, "--body-file", body_path,
                "--assignee", "ai-teammate",
            )
            print(out.strip())
            return
    gh(
        "issue", "comment", str(number), "--repo", repo,
        "--body-file", body_path,
    )
    print(f"Updated {label} issue #{number}")


def close_issue(repo: str, run_url: str, label: str) -> None:
    """Close on green main only after its linked optimization PR has merged."""
    open_issues = issues(repo, "open", label)
    if not open_issues:
        return
    number = max(int(i["number"]) for i in open_issues)
    linked = linked_open_prs(repo, number)
    if linked:
        print(
            f"::notice::{label} issue #{number} stays open: "
            f"open fix PR(s) {', '.join(f'#{n}' for n in linked)}; "
            "a green run closes it only after the fix merges.",
        )
        return
    gh(
        "issue", "comment", str(number), "--repo", repo,
        "--body", f"Fits under budget on main: {run_url} — closing.",
    )
    gh("issue", "close", str(number), "--repo", repo)
    print(f"Closed {label} issue #{number}")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    file_parser = sub.add_parser("file", help="update the tracker on a red run")
    file_parser.add_argument("--body", required=True, help="breach markdown path")
    file_parser.add_argument("--title", default=TITLE)
    close_parser = sub.add_parser("close", help="close the tracker on a green run")
    close_parser.add_argument("--run-url", required=True)
    for command_parser in (file_parser, close_parser):
        command_parser.add_argument("--repo", required=True)
        command_parser.add_argument("--ref", required=True, dest="ref_name")
        command_parser.add_argument("--label", default=LABEL)
    args = parser.parse_args(argv)

    if args.ref_name != "main":
        print(
            "::notice::duration-budget tracker is read-only on "
            f"{args.ref_name}; only main mutates repository-global issues.",
        )
        return 0
    if args.command == "file":
        file_issue(args.repo, str(Path(args.body)), args.label, args.title)
    else:
        close_issue(args.repo, args.run_url, args.label)
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (RuntimeError, json.JSONDecodeError) as exc:
        print(f"::error::duration-budget tracker: {exc}", file=sys.stderr)
        raise SystemExit(1)
