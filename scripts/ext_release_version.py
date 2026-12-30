#!/usr/bin/env python3
"""Extension release-version resolver (gh-2794).

Every fa Chrome extension artifact must identify the exact source it was
built from: release builds carry the release tag's numeric Chrome
version, non-release builds carry a deterministic git-derived
development version. This script is the SINGLE decision point —
scripts/build_browser_ext.sh calls it before the staged manifest
(build/pack/manifest.json) is written, so the zip and the unpacked
directory can never diverge (one artifact truth).

Chrome `version` contract (manifest reference): one to four
dot-separated integers, each 0..65535, no empty/malformed components.

Identity rules
--------------
  --release TAG    Explicit release input, wired from the workflow's
                   tag (ci.yml build-extension passes ${GITHUB_REF_NAME}).
                   Authoritative and strict: a malformed, overflowing,
                   EMPTY value, or a dirty tree fails the build — a
                   release version is a claim about source identity, so
                   a silent fallback (e.g. to the source manifest's
                   0.3.0 placeholder) is a supply-chain correctness
                   failure, never a warning.
  (dev path)       git describe --tags --long --dirty at HEAD:
                     v1.0.78-0-g<sha>            → 1.0.78   (exact tag:
                       never gains a spurious fourth component)
                     v1.0.78-5-g<sha>            → 1.0.78.5  (commits
                       ahead ride the fourth component)
                     v1.0.78-0-g<sha>-dirty      → 1.0.78, dirty marked
                       in version_name (diagnostic only)
                     no describable tags (shallow checkout) → declared
                       non-release fallback 0.0.0 + reason. Dev legs
                       only — the release leg always passes --release,
                       so this branch can never dress a release up as
                       0.0.0.
  --published-floor V   E4 (downgrade guard), honest form: when the
                   caller CAN name the already-published extension
                   version, a lower release input is rejected. No store
                   API source exists in this repo, so nothing passes a
                   floor today — the comparison exists and is tested,
                   and a missing floor never fabricates a successful
                   comparison.

  --describe STR   Injection seam for IO-free unit tests: feed the
                   describe output directly ('' = describe unavailable).
                   Without it, git is queried in the current directory.

Output: "version=<v>" and "version_name=<diag>" key=value lines on
stdout (version_name: full release tag / full describe / fallback
reason — the diagnostic identity the ticket's capability table asks
for). --json emits one machine-readable object instead. Diagnostics go
to stderr. Failure messages name the offending VALUE — never secrets,
file names, or local file contents (E6: metadata carries only tags,
numeric counts, commit ids and dirty state).

Exit codes: 0 resolved; 1 resolution/validation failure (loud); 2 CLI
misuse.
"""

import json
import re
import subprocess
import sys

# The declared non-release development fallback (E1: shallow checkout
# without tags). Deliberately a reviewable constant — never a silent
# passthrough of the source manifest's placeholder version.
FALLBACK_VERSION = "0.0.0"
FALLBACK_REASON = "no describable git tags (shallow checkout or tagless repo)"
FALLBACK_VERSION_NAME = "0.0.0-dev (no describable git tags)"

# Chrome: one to four dot-separated integers, 0..65535 each.
CHROME_VERSION = re.compile(r"^\d{1,5}(\.\d{1,5}){0,3}$")
MAX_COMPONENT = 65535

# git describe --tags --long output: <tag>-<n>-g<sha>[dirty]. Greedy tag
# so the LAST -<n>-g<sha> segment wins even for odd tag names.
DESCRIBE = re.compile(
    r"^(?P<tag>.+)-(?P<n>\d+)-g(?P<sha>[0-9a-fA-F]+)(?P<dirty>-dirty)?$"
)


def fail(msg: str) -> "None":
    print(f"::error title=ext-release-version::{msg}", file=sys.stderr)
    sys.exit(1)


def usage(msg: str) -> "None":
    print(f"::error title=ext-release-version-usage::{msg}", file=sys.stderr)
    sys.exit(2)


def validate_chrome_version(value: str, what: str) -> str:
    if not CHROME_VERSION.match(value):
        fail(
            f"{what} {value!r} is not a valid Chrome extension version "
            "(one to four dot-separated integers, each 0..65535)"
        )
    for comp in value.split("."):
        if int(comp) > MAX_COMPONENT:
            fail(
                f"{what} {value!r} overflows Chrome's version range "
                f"(component {comp} > {MAX_COMPONENT})"
            )
    return value


def strip_v(tag: str) -> str:
    return tag[1:] if tag[:1] in ("v", "V") else tag


def numeric_tag(tag: str, what: str) -> str:
    return validate_chrome_version(strip_v(tag), what)


def version_gt(a: str, b: str) -> bool:
    """True when numeric version a is strictly greater than b (E4)."""
    pa = [int(x) for x in a.split(".")]
    pb = [int(x) for x in b.split(".")]
    width = max(len(pa), len(pb))
    pa += [0] * (width - len(pa))
    pb += [0] * (width - len(pb))
    return pa > pb


def git_describe() -> "str | None":
    """The real describe (IO path); None when git yields nothing."""
    try:
        res = subprocess.run(
            ["git", "describe", "--tags", "--long", "--dirty"],
            capture_output=True,
            text=True,
            timeout=60,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    if res.returncode != 0:
        return None
    return res.stdout.strip() or None


def resolve(args: "dict") -> dict:
    release = args["release"]
    injected = args["describe"]

    describe = injected if injected is not None else git_describe()
    dirty = bool(describe and describe.endswith("-dirty"))
    describable = bool(describe)

    if release is not None:
        # Release identity: the explicit tag is authoritative. A
        # release leg must be able to prove its tree state — with no
        # describable source (tagless/shallow checkout) the clean-tree
        # claim is unprovable, so the build fails instead of trusting
        # the input blindly (E1: a tagged/release leg fails rather than
        # silently shipping a stale identity).
        if not release:
            fail("empty release version input (the workflow tag must be "
                 "wired into --release-version)")
        version = numeric_tag(release, "release version")
        if not describe:
            # None OR '' — '' is the documented "describe unavailable"
            # injection-seam value and must fail exactly like a real
            # unprovable checkout (gh-2794 rework thread 1).
            fail(
                "release build cannot prove its tree state: git describe "
                "is unavailable here (tagless or shallow checkout) — a "
                "release version is a claim about source identity, "
                "refusing to package unverified"
            )
        if dirty:
            fail(
                "release build refused: the working tree is dirty — a "
                "release version claims the exact tagged source, so "
                "package from a clean checkout (file state intentionally "
                "not listed)"
            )
        if args["floor"] is not None:
            floor = validate_chrome_version(
                strip_v(args["floor"]), "published-floor"
            )
            if version_gt(floor, version):
                fail(
                    f"downgrade refused: release version {version} is "
                    f"lower than the published extension version {floor}"
                )
        return {
            "version": version,
            "version_name": release,
            "source": "release",
            "describe": describe,
            "dirty": False,
            "fallback_reason": None,
        }

    # Development path: derive from describe, fall back loudly.
    if not describable:
        return {
            "version": FALLBACK_VERSION,
            "version_name": FALLBACK_VERSION_NAME,
            "source": "fallback",
            "describe": None,
            "dirty": False,
            "fallback_reason": FALLBACK_REASON,
        }

    m = DESCRIBE.match(describe)
    if not m:
        fail(
            f"ambiguous git describe {describe!r} — expected "
            "<tag>-<n>-g<sha>[-dirty]; refusing to guess a version"
        )
    tag = m.group("tag")
    ahead = int(m.group("n"))
    base = numeric_tag(tag, "nearest tag in describe")
    if ahead == 0 and not dirty:
        # Exact release tag: never a spurious fourth component (E2).
        version = base
        version_name = tag
    elif ahead == 0:
        version = base
        version_name = describe
    else:
        candidate = f"{base}.{ahead}"
        if candidate.count(".") > 3:
            fail(
                f"version overflow: commits-ahead component on tag {tag!r} "
                f"would produce {candidate!r} — five+ components exceed "
                "Chrome's four-component maximum"
            )
        validate_chrome_version(candidate, "development version")
        version = candidate
        version_name = describe
    return {
        "version": version,
        "version_name": version_name,
        "source": "describe",
        "describe": describe,
        "dirty": dirty,
        "fallback_reason": None,
    }


def main() -> int:
    argv = sys.argv[1:]
    args = {"release": None, "describe": None, "floor": None, "json": False}
    i = 0
    while i < len(argv):
        a = argv[i]
        if a == "--json":
            args["json"] = True
        elif a in ("--release", "--describe", "--published-floor"):
            if i + 1 >= len(argv):
                usage(f"{a} needs a value")
            args[
                {"--release": "release", "--describe": "describe",
                 "--published-floor": "floor"}[a]
            ] = argv[i + 1]
            i += 1
        else:
            usage(
                f"unknown argument {a!r} — usage: ext_release_version.py "
                "[--release TAG] [--describe STR] "
                "[--published-floor V] [--json]"
            )
        i += 1

    out = resolve(args)

    # E6 defense in depth: the metadata may carry only tags, numeric
    # counts, commit ids and dirty state — never paths or file contents.
    for key in ("version", "version_name"):
        value = out[key]
        if "/" in value or "\\" in value or "\n" in value:
            fail(f"internal error: {key} metadata carries path-like bytes")

    if args["json"]:
        print(json.dumps(out, indent=2))
        return 0
    print(f"version={out['version']}")
    print(f"version_name={out['version_name']}")
    line = (
        f"ext-release-version: {out['version']} "
        f"(source: {out['source']}"
        + (f", describe: {out['describe']}" if out["describe"] else "")
        + (f", fallback: {out['fallback_reason']}" if out["fallback_reason"] else "")
        + ")"
    )
    print(line, file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
