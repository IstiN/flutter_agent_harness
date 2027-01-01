#!/usr/bin/env python3
"""PR-time size-budget projection for the macOS/iOS floors (gh-2918).

v1.0.937 (run 53051985509, ci-red #2910): PR #2898 added
`flutter_app/assets/models/smart_turn_v3.onnx` (8,679,182 B), pre-merge
CI had no size-floor signal, and the next tag train red at the
`Size manifest + budget gate (mac zip)` step on both arches. The #1096
gate only ever measures REAL artifacts (build-macos.yml mac zip,
build-mobile.yml IPA — release-only producers).

This tool closes the gap with pure math, no build: a declared
`flutter_app` asset (pubspec `assets:`/`fonts:` entry) bundles
byte-identically into every `flutter_assets` subtree, so the projected
manifest of each committed floor is exactly

    floor rows  +  (added / updated / removed shipped files)

with TOTAL adjusted by the byte deltas. The projection is then gated by
the REAL `scripts/size_manifest.py check` on a materialized sparse tree
— the same +5% per-line budget, the same NEW-line share (>5% of the old
first-party TOTAL), the same first-party TOTAL rule, byte-identical
output. `size_manifest.py` itself is imported, never modified: the
tag-train gate and its pinned tests stay untouched.

Families (resolved from the baseline file name — refuse unknowns):
  fa-macos-*  Fa.app/Contents/Frameworks/App.framework/Versions/A/
              Resources/flutter_assets/<declared-path>
  fa-ios      Payload/Runner.app/Frameworks/App.framework/
              flutter_assets/<declared-path>

Honest scope (printed as a coverage note on every run):
  - projected     — declared asset files (files AND directory entries;
                    `packages/<pkg>/pubspec.yaml` assets map to
                    `<prefix>/packages/<pkg>/<path>` the same way);
  - undeclared    — changed files under an asset root that no pubspec
                    declares: they cannot ship, so they are NOT projected,
                    and a ::warning names them (a declaration mistake
                    must read as a warning, not a silent pass);
  - not projectable — everything else (Dart AOT growth, dependency
                    frameworks, Runner/Xcode changes...): printed, not
                    guessed. The compile-proof leg (ci.yml `build-macos`
                    debug) and the tag-train artifact gates cover that
                    class; this projection is the asset-weight net.

Usage:
  size_project_pr.py check --baseline FILE [--baseline FILE ...]
                           (--base SHA --head SHA | --delta-file FILE)
                           [--budget-pct 5] [--forbid REGEX]...
      Gate one or more floors against the PR delta. Exit 1 on any
      budget breach (the real gate's output), 2 on tooling errors.
  size_project_pr.py project --baseline FILE --delta-file FILE --out DIR
      Materialize the projected manifest tree (sparse files).
  size_project_pr.py reseed --baseline FILE --delta-file FILE
      Rewrite an EXISTING floor from the projected shape (the documented
      intentional-growth escape hatch; commit the rewritten file). The
      output is the byte-exact `size_manifest.write_baseline` shape.
  size_project_pr.py selftest

Delta-file format (one row per changed file; what `--base/--head` git
mode derives from `git diff --name-status`):
  <status>\t<size>\t<repo-relative-path>
status A|M|D; size is the HEAD-side size for A/M and the BASE-side size
for D (it is subtracted from TOTAL; a removal of a row the floor does
not track is untracked noise, like in the real gate).

Baseline TOTAL semantics: TOTAL covers the whole artifact (including
sub-64 KiB payload), so it is adjusted by every mapped byte delta, and
the materialized tree carries the sub-floor remainder as filler chunks
below MIN_BYTES — exactly how the pinned fixture tests stand in for the
real zips (test/ci_2817_macos_size_floor_test.dart pattern).
"""

import argparse
import math
import re
import subprocess
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import size_manifest  # noqa: E402  (the REAL gate — imported, not modified)

# Sub-floor filler chunk: strictly below size_manifest.MIN_BYTES so the
# gate excludes filler rows from the manifest while TOTAL still counts
# them (same trick as the dart floor fixtures).
FILLER_CHUNK = 62183

# Where each family's flutter_assets bundle lands in the artifact
# manifest (verified against the committed floor rows: silero_vad.onnx
# ships at exactly these paths on every platform).
FAMILY_PREFIXES = {
    "macos": (
        "Fa.app/Contents/Frameworks/App.framework/Versions/A/Resources/"
        "flutter_assets"
    ),
    "ios": "Payload/Runner.app/Frameworks/App.framework/flutter_assets",
}

# A changed file under these repo roots is asset-shaped: if it is not in
# the declared shipped set it gets the undeclared ::warning (it cannot
# ship, but the author probably meant it to).
ASSETISH_RE = re.compile(r"^(flutter_app/assets/|packages/[^/]+/assets/)")


def family_of(baseline_path: str) -> str:
    name = Path(baseline_path).name
    if name.startswith("fa-macos-"):
        return "macos"
    if name.startswith("fa-ios"):
        return "ios"
    raise SystemExit(
        f"size_project_pr: unknown floor family for {baseline_path} — "
        "expected fa-macos-* or fa-ios (fa-extension has its own "
        "real-artifact PR gate: extension-size-gate)"
    )


def prefix_of(family: str) -> str:
    return FAMILY_PREFIXES[family]


# ── pubspec shipped-asset set ────────────────────────────────────────────


def parse_pubspec_asset_entries(text: str, pubspec_dir: str) -> "list[str]":
    """Declared asset entries (paths relative to [pubspec_dir]).

    Line-based on purpose: the gate runs on a bare python3 runner with
    no PyYAML. Covers `flutter: assets:` list entries (files and
    directories) and `flutter: fonts:` `asset:` lines. Entries may
    re-export other packages (`packages/<pkg>/...`).
    """
    entries = []
    in_flutter = in_assets = in_fonts = False
    for raw in text.splitlines():
        line = raw.rstrip()
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        indent = len(line) - len(line.lstrip())
        if indent == 0:
            in_flutter = stripped == "flutter:"
            in_assets = in_fonts = False
            continue
        if not in_flutter:
            continue
        if indent <= 2:
            in_assets = stripped == "assets:"
            in_fonts = stripped == "fonts:"
            continue
        if in_assets and stripped.startswith("- "):
            entries.append(stripped[2:].strip().strip("'\""))
        elif in_fonts and stripped.startswith("asset:"):
            entries.append(stripped[len("asset:"):].strip().strip("'\""))
    return [f"{pubspec_dir}/{e}" if pubspec_dir else e for e in entries]


def pubspec_roots(root: Path) -> "list[str]":
    """pubspec dirs whose flutter assets can ship into the app bundle."""
    dirs = ["flutter_app"]
    packages = root / "packages"
    if packages.is_dir():
        dirs += sorted(
            f"packages/{p.name}"
            for p in packages.iterdir()
            if (p / "pubspec.yaml").is_file()
        )
    return dirs


def read_text_at(root: Path, repo_path: str, rev: "str | None") -> str:
    if rev is None:
        return (root / repo_path).read_text()
    out = subprocess.run(
        ["git", "show", f"{rev}:{repo_path}"],
        cwd=root, capture_output=True, text=True, check=True,
    )
    return out.stdout


def list_tree(root: Path, repo_dir: str, rev: "str | None") -> "list[str]":
    """Every file under repo_dir (git tree at rev, or the worktree)."""
    if rev is not None:
        out = subprocess.run(
            ["git", "ls-tree", "-r", "--name-only", rev, "--", repo_dir],
            cwd=root, capture_output=True, text=True, check=True,
        )
        return [l for l in out.stdout.splitlines() if l]
    base = root / repo_dir
    if not base.is_dir():
        return []
    return [
        str(p.relative_to(root).as_posix())
        for p in sorted(base.rglob("*"))
        if p.is_file() and not p.is_symlink()
    ]


def shipped_asset_map(root: Path, rev: "str | None") -> "ShippedAssets":
    """Resolve the pubspec-declared shipped-asset set at [rev].

    The artifact manifest key is the pubspec-dir-relative entry for
    flutter_app and `packages/<name>/<entry>` for local packages
    (Flutter bundles package assets under `packages/<name>/`); a
    `packages/...` re-export entry keys verbatim (the referenced file
    lives in the external package, not this repo). Directory entries
    ship every file under them — captured as BOTH the files that exist
    at [rev] AND a prefix rule, so a PR adding a brand-new file inside a
    declared directory projects correctly in delta-file mode too.
    """
    exact: "dict[str, str]" = {}
    dir_prefixes: "list[tuple[str, str]]" = []  # (repo_dir, key_base)
    for pubspec_dir in pubspec_roots(root):
        text = read_text_at(root, f"{pubspec_dir}/pubspec.yaml", rev)
        name_m = re.match(r"name:\s*(\S+)", text, re.M)

        def to_key(repo_rel: str, pubspec_dir: str = pubspec_dir,
                   pkg_name: "str | None" = name_m.group(1)
                   if name_m else None) -> str:
            if pubspec_dir == "flutter_app" or repo_rel.startswith(
                "packages/"
            ):
                return repo_rel
            return f"packages/{pkg_name}/{repo_rel}"

        for entry_full in parse_pubspec_asset_entries(text, pubspec_dir):
            # parse_… returns repo-relative entries; the mapping below
            # works on pubspec-dir-relative ones.
            entry = (
                entry_full[len(pubspec_dir) + 1:]
                if entry_full.startswith(f"{pubspec_dir}/")
                else entry_full
            )
            if entry.startswith("packages/"):
                # Re-export of another (external) package's asset.
                if file_exists_at(root, entry, rev):
                    exact[entry] = entry
                continue
            repo_entry = f"{pubspec_dir}/{entry}"
            if entry.endswith("/") or _is_dir_at(root, repo_entry, rev):
                repo_dir = repo_entry.rstrip("/")
                key_base = to_key(repo_dir[len(pubspec_dir) + 1:])
                dir_prefixes.append((repo_dir, key_base))
                for f in list_tree(root, repo_dir, rev):
                    exact[f] = to_key(f[len(pubspec_dir) + 1:])
            elif file_exists_at(root, repo_entry, rev):
                exact[repo_entry] = to_key(entry)
    return ShippedAssets(exact, dir_prefixes)


class ShippedAssets:
    """pubspec-declared shipped set: exact file map + directory rules."""

    def __init__(self, exact: "dict[str, str]",
                 dir_prefixes: "list[tuple[str, str]]"):
        self.exact = exact
        self._prefixes = sorted(dir_prefixes, key=lambda p: -len(p[0]))

    def resolve(self, repo_path: str) -> "str | None":
        """Artifact manifest key for a repo file, or None (not shipped)."""
        key = self.exact.get(repo_path)
        if key is not None:
            return key
        for repo_dir, key_base in self._prefixes:
            if repo_path.startswith(repo_dir + "/"):
                return key_base + "/" + repo_path[len(repo_dir) + 1:]
        return None


def _is_dir_at(root: Path, repo_path: str, rev: "str | None") -> bool:
    if rev is None:
        return (root / repo_path).is_dir()
    out = subprocess.run(
        ["git", "cat-file", "-t", f"{rev}:{repo_path}"],
        cwd=root, capture_output=True, text=True,
    )
    return out.returncode == 0 and out.stdout.strip() == "tree"


def file_exists_at(root: Path, repo_path: str, rev: "str | None") -> bool:
    if rev is None:
        return (root / repo_path).is_file()
    out = subprocess.run(
        ["git", "cat-file", "-t", f"{rev}:{repo_path}"],
        cwd=root, capture_output=True, text=True,
    )
    return out.returncode == 0 and out.stdout.strip() == "blob"


def artifact_path(family: str, key: str) -> str:
    return prefix_of(family) + "/" + key


# ── deltas ───────────────────────────────────────────────────────────────


LFS_POINTER_RE = re.compile(rb"^version https://git-lfs", re.M)


def parse_lfs_size(content: bytes) -> "int | None":
    """True size from an LFS pointer blob (`size N` line), else None."""
    if not LFS_POINTER_RE.match(content):
        return None
    m = re.search(rb"^size (\d+)$", content, re.M)
    return int(m.group(1)) if m else None


def git_blob_size(root: Path, rev: str, path: str) -> "int | None":
    out = subprocess.run(
        ["git", "cat-file", "-s", f"{rev}:{path}"],
        cwd=root, capture_output=True, text=True,
    )
    if out.returncode != 0:
        return None
    size = int(out.stdout.strip())
    # An LFS-tracked file's git blob is a ~130-byte pointer; the true
    # size lives in the pointer's `size` line (goldens are LFS here).
    peek = subprocess.run(
        ["git", "cat-file", "blob", f"{rev}:{path}"],
        cwd=root, capture_output=True, check=False,
    ).stdout[:4096]
    true = parse_lfs_size(peek)
    return true if true is not None else size


def git_deltas(root: Path, base: str, head: str) -> "list[Delta]":
    """`git diff --name-status` between base...head as Delta rows."""
    out = subprocess.run(
        ["git", "diff", "--name-status", "-z", "--find-renames",
         f"{base}...{head}"],
        cwd=root, capture_output=True, text=True, check=True,
    )
    fields = out.stdout.split("\0")
    rows = []
    i = 0
    while i < len(fields):
        status = fields[i]
        if not status:
            break
        if status[0] in ("R", "C"):
            old, new = fields[i + 1], fields[i + 2]
            i += 3
            old_size = git_blob_size(root, base, old)
            if old_size is not None:
                rows.append(Delta("D", old_size, old))
            new_size = git_blob_size(root, head, new)
            if new_size is not None:
                rows.append(Delta("A", new_size, new))
            continue
        path = fields[i + 1]
        i += 2
        if status == "D":
            size = git_blob_size(root, base, path)
            if size is not None:
                rows.append(Delta("D", size, path))
            continue
        size = git_blob_size(root, head, path)
        if size is not None:
            rows.append(Delta("A" if status == "A" else "M", size, path))
    return rows


def read_delta_file(path: str) -> "list[Delta]":
    rows = []
    for n, line in enumerate(Path(path).read_text().splitlines(), 1):
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        parts = line.split("\t")
        if len(parts) != 3 or parts[0] not in ("A", "M", "D"):
            raise SystemExit(
                f"size_project_pr: {path}:{n}: expected "
                "<status>\\t<size>\\t<repo-path> (A|M|D), got: {line!r}"
            )
        rows.append(Delta(parts[0], int(parts[1]), parts[2]))
    return rows


class Delta:
    """One changed file: `<status>\t<size>\t<repo-path>` (see module doc)."""

    def __init__(self, status: str, size: int, path: str):
        self.status = status
        self.size = size
        self.path = path


# ── projection + materialization ─────────────────────────────────────────


def project(baseline_path: str, deltas: "list[Delta]", family: str,
            root: Path, rev: "str | None") -> "tuple[dict[str, int], dict]":
    """Floor rows + mapped delta rows → projected manifest (+ buckets)."""
    floor = size_manifest.load_baseline(Path(baseline_path))
    projected = dict(floor)
    total = floor["TOTAL"]
    shipped = shipped_asset_map(root, rev).resolve
    buckets = {"projected": [], "undeclared": [], "not_projectable": []}

    for d in deltas:
        key = shipped(d.path)
        if key is not None:
            artifact = artifact_path(family, key)
            buckets["projected"].append(f"{d.status} {d.path} ({artifact})")
            if d.status == "D":
                old = projected.pop(artifact, None)
                if old is not None:
                    total -= old
                # A removal the floor never tracked is sub-floor noise —
                # TOTAL keeps its baked-in bytes (upper bound, strict).
            else:
                old = projected.get(artifact)
                total += d.size if old is None else d.size - old
                projected[artifact] = d.size
            continue
        if d.status != "D" and ASSETISH_RE.match(d.path):
            buckets["undeclared"].append(d.path)
            continue
        buckets["not_projectable"].append(f"{d.status} {d.path}")

    projected["TOTAL"] = total
    return projected, buckets


def print_coverage(buckets: dict) -> None:
    print(
        f"coverage: {len(buckets['projected'])} projected, "
        f"{len(buckets['undeclared'])} undeclared (warned), "
        f"{len(buckets['not_projectable'])} not projectable"
    )
    for path in buckets["undeclared"][:10]:
        print(
            f"::warning::size_project_pr: {path} changed but is not "
            "declared in a pubspec assets:/fonts: list — it cannot ship, "
            "so it is NOT projected (declare it if it is meant to bundle)"
        )
    if len(buckets["undeclared"]) > 10:
        print(f"  ... and {len(buckets['undeclared']) - 10} more")
    if buckets["not_projectable"]:
        print(
            "not projectable from the diff alone (code weight — the "
            "compile-proof leg and the tag-train artifact gates cover "
            "these):"
        )
        for row in buckets["not_projectable"][:10]:
            print(f"  {row}")
        if len(buckets["not_projectable"]) > 10:
            print(f"  ... and {len(buckets['not_projectable']) - 10} more")


def materialize(projected: "dict[str, int]", out: Path) -> None:
    """Sparse tree whose scan reproduces the projected manifest exactly."""
    tracked = {k: v for k, v in projected.items() if k != "TOTAL"}
    filler = projected["TOTAL"] - sum(tracked.values())
    if filler < 0:
        print(
            "::warning::size_project_pr: projected TOTAL below the "
            "tracked-row sum (mass sub-floor removals) — materializing "
            "the tracked rows only (upper bound, strict)"
        )
        filler = 0
    for name, size in tracked.items():
        path = out / name
        path.parent.mkdir(parents=True, exist_ok=True)
        with path.open("wb") as f:
            f.truncate(size)
    if filler > 0:
        chunks = math.ceil(filler / FILLER_CHUNK)
        sub = out / "_sub_floor_payload"
        sub.mkdir(parents=True, exist_ok=True)
        for i in range(chunks):
            size = min(FILLER_CHUNK, filler - FILLER_CHUNK * (chunks - 1)) \
                if i == chunks - 1 else FILLER_CHUNK
            with (sub / f"filler_{i}.bin").open("wb") as f:
                f.truncate(size)


# ── commands ─────────────────────────────────────────────────────────────


def _root_of(args) -> Path:
    return Path(getattr(args, "root", None) or Path.cwd())


def cmd_check(args) -> int:
    root = _root_of(args)
    rev = None
    if args.delta_file:
        deltas = read_delta_file(args.delta_file)
    else:
        if not args.base or not args.head:
            raise SystemExit(
                "size_project_pr: check needs --base/--head or "
                "--delta-file"
            )
        rev = args.head
        deltas = git_deltas(root, args.base, args.head)
    print(f"size_project_pr: {len(deltas)} changed file(s) in the PR delta")
    rc = 0
    with tempfile.TemporaryDirectory(prefix="gh2918_projected_") as td:
        for i, baseline in enumerate(args.baseline):
            family = family_of(baseline)
            projected, buckets = project(baseline, deltas, family, root, rev)
            print(f"== {family} floor projection ({baseline}) ==")
            print_coverage(buckets)
            # One tree PER BASELINE — two floors can share a family
            # (fa-macos-arm64 + fa-macos-x64 are both 'macos'), and a
            # shared dir would leak the previous floor's rows into this
            # projection.
            tree = Path(td) / f"proj_{i}"
            tree.mkdir(parents=True, exist_ok=True)
            materialize(projected, tree)
            rc_i = size_manifest.check(
                tree, Path(baseline), args.budget_pct, forbid=args.forbid,
            )
            if rc == 0:
                rc = rc_i
    return rc


def cmd_project(args) -> int:
    root = _root_of(args)
    deltas = read_delta_file(args.delta_file)
    family = family_of(args.baseline)
    projected, buckets = project(args.baseline, deltas, family, root, None)
    print(f"== {family} floor projection ({args.baseline}) ==")
    print_coverage(buckets)
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    materialize(projected, out)
    print(size_manifest.fmt_table(projected))
    return 0


def cmd_reseed(args) -> int:
    root = _root_of(args)
    deltas = read_delta_file(args.delta_file)
    family = family_of(args.baseline)
    baseline = Path(args.baseline)
    if not baseline.exists():
        raise SystemExit(
            f"size_project_pr: reseed overwrites an EXISTING floor — "
            f"{baseline} missing (arm a new floor via --init-if-missing "
            "on the real artifact, not here)"
        )
    projected, _ = project(str(baseline), deltas, family, root, None)
    size_manifest.write_baseline(baseline, projected)
    print(
        f"::notice::size_project_pr: {baseline} RESEEDED from the "
        f"projected {family} shape — COMMIT the rewritten floor to make "
        "it the new shape"
    )
    print(size_manifest.fmt_table(projected))
    return 0


# ── selftest ─────────────────────────────────────────────────────────────


def selftest() -> int:
    """Synthetic-repo assertions; exits nonzero on any failure."""
    import shutil

    ok = True

    def expect(label, actual, wanted):
        nonlocal ok
        status = "ok" if actual == wanted else "FAIL"
        if actual != wanted:
            ok = False
        print(f"  [{status}] {label}: {actual!r} (want {wanted!r})")

    td = Path(tempfile.mkdtemp(prefix="gh2918_selftest_"))
    try:
        # Synthetic repo: flutter_app + one package, floor-shaped tsvs.
        fa = td / "flutter_app"
        (fa / "assets" / "models").mkdir(parents=True)
        (fa / "assets" / "fonts").mkdir(parents=True)
        pkg = td / "packages" / "probe_pkg"
        (pkg / "assets").mkdir(parents=True)
        (fa / "pubspec.yaml").write_text(
            "name: app\n"
            "flutter:\n"
            "  assets:\n"
            "    - assets/models/\n"
            "    - assets/fonts/\n"
            "  fonts:\n"
            "    - family: Probe\n"
            "      fonts:\n"
            "        - asset: assets/fonts/Probe-Bold.ttf\n"
        )
        (pkg / "pubspec.yaml").write_text(
            "name: probe_pkg\n"
            "flutter:\n"
            "  assets:\n"
            "    - assets/\n"
        )
        model = b"\0" * (128 * 1024)
        (fa / "assets" / "models" / "silero.onnx").write_bytes(model)
        (fa / "assets" / "fonts" / "Probe-Bold.ttf").write_bytes(
            b"\0" * (96 * 1024)
        )
        (fa / "assets" / "undeclared.bin").write_bytes(b"\0" * (70 * 1024))
        (pkg / "assets" / "probe.dat").write_bytes(b"\0" * (80 * 1024))

        floor_rows = {
            3_000_000: "Fa.app/Contents/Frameworks/App.framework/"
                       "Versions/A/App",
            2327524: "Fa.app/Contents/Frameworks/App.framework/Versions/"
                     "A/Resources/flutter_assets/assets/models/silero.onnx",
            7_000_000: "TOTAL",
        }
        floor = td / "fa-macos-selftest.tsv"
        floor.write_text(
            "".join(f"{b}\t{n}\n" for b, n in sorted(
                floor_rows.items(), key=lambda kv: kv[1])))

        # Mapping: declared file + dir entry + package asset all project;
        # the undeclared sibling warns and stays out.
        rows = read_delta_file(str(_write_tmp_td(
            td, "delta.tsv",
            "A\t8679182\tflutter_app/assets/models/smart.onnx\n"
            "M\t2412524\tflutter_app/assets/models/silero.onnx\n"
            "A\t90384\tflutter_app/assets/fonts/Probe-ExtraBold.ttf\n"
            "A\t88336\tpackages/probe_pkg/assets/probe2.dat\n"
            "A\t512\tflutter_app/assets/undeclared.bin\n"
            "M\t4096\tlib/src/agent/agent_loop.dart\n")))
        projected, buckets = project(
            str(floor), rows, "macos", td, None)
        expect("declared new asset projected", any(
            k.endswith("flutter_assets/assets/models/smart.onnx")
            for k in projected), True)
        expect("declared growth projected", any(
            k.endswith("flutter_assets/assets/models/silero.onnx")
            and projected[k] == 2412524 for k in projected), True)
        expect("dir-entry expansion projected", any(
            k.endswith("flutter_assets/assets/fonts/Probe-ExtraBold.ttf")
            for k in projected), True)
        expect("package asset projected under packages/<pkg>", any(
            "flutter_assets/packages/probe_pkg/assets/probe2.dat" in k
            for k in projected), True)
        expect("undeclared file NOT projected", any(
            "undeclared.bin" in k for k in projected), False)
        expect("code delta not projected", any(
            "agent_loop" in k for k in projected), False)
        expect("undeclared bucket flagged", len(
            buckets["undeclared"]) >= 1, True)
        expect("TOTAL = 7MB + 8679182 + 85000 + 90384 + 88336",
               projected["TOTAL"],
               7_000_000 + 8679182 + (2412524 - 2327524) + 90384 + 88336)

        # Gate: the projected shape breaches (+NEW heavy line) vs a
        # +5%-within shape passes.
        heavy = read_delta_file(str(_write_tmp_td(
            td, "heavy.tsv",
            "A\t6000000\tflutter_app/assets/models/smart.onnx\n")))
        proj_heavy, _ = project(str(floor), heavy, "macos", td, None)
        tree = td / "tree_heavy"
        tree.mkdir()
        materialize(proj_heavy, tree)
        expect("heavy NEW row fails the real gate",
               size_manifest.check(tree, floor, 5.0), 1)
        light = read_delta_file(str(_write_tmp_td(
            td, "light.tsv",
            "A\t100000\tflutter_app/assets/models/smart.onnx\n")))
        proj_light, _ = project(str(floor), light, "macos", td, None)
        tree2 = td / "tree_light"
        tree2.mkdir()
        materialize(proj_light, tree2)
        expect("sub-share new row passes the real gate",
               size_manifest.check(tree2, floor, 5.0), 0)

        # Reseed round-trip: reseed(floor copy, heavy) then check → 0.
        floor2 = td / "fa-macos-selftest2.tsv"
        floor2.write_text(floor.read_text())
        expect("reseed exits 0", cmd_reseed(_args(
            baseline=str(floor2), root=str(td), delta_file=str(
                _write_tmp_td(
                    td, "reseed.tsv",
                    "A\t6000000\tflutter_app/assets/models/smart.onnx\n")))),
            0)
        expect("reseeded floor re-checks green", size_manifest.check(
            tree, floor2, 5.0), 0)

        # Family resolution refuses unknown floors.
        try:
            family_of("fa-extension.tsv")
            expect("unknown family raises", False, True)
        except SystemExit:
            expect("unknown family raises", True, True)

        # LFS pointer size parse.
        pointer = (
            b"version https://git-lfs.github.com/spec/v1\n"
            b"oid sha256:abc\nsize 8679182\n"
        )
        expect("lfs pointer size parsed", parse_lfs_size(pointer), 8679182)
        expect("plain blob not lfs", parse_lfs_size(b"\0ONNX"), None)

        # Git mode: a tiny real repo exercises the diff plumbing.
        repo = td / "gitrepo"
        repo.mkdir()
        for cmd in (
            ["git", "init", "-q"], ["git", "config", "user.email", "t@t"],
            ["git", "config", "user.name", "t"],
        ):
            subprocess.run(cmd, cwd=repo, check=True,
                           capture_output=True)
        (repo / "flutter_app").mkdir()
        (repo / "flutter_app" / "pubspec.yaml").write_text(
            "flutter:\n  assets:\n    - assets/models/a.onnx\n")
        (repo / "flutter_app" / "assets").mkdir()
        (repo / "flutter_app" / "assets" / "a.onnx").write_bytes(b"\0" * 64)
        subprocess.run(["git", "add", "-A"], cwd=repo, check=True,
                       capture_output=True)
        subprocess.run(["git", "commit", "-qm", "base"], cwd=repo,
                       check=True, capture_output=True)
        base_sha = subprocess.run(
            ["git", "rev-parse", "HEAD"], cwd=repo, capture_output=True,
            text=True, check=True).stdout.strip()
        (repo / "flutter_app" / "assets" / "a.onnx").write_bytes(
            b"\0" * 128)
        (repo / "flutter_app" / "assets" / "b.onnx").write_bytes(
            b"\0" * 96)
        subprocess.run(["git", "add", "-A"], cwd=repo, check=True,
                       capture_output=True)
        subprocess.run(["git", "commit", "-qm", "head"], cwd=repo,
                       check=True, capture_output=True)
        head_sha = subprocess.run(
            ["git", "rev-parse", "HEAD"], cwd=repo, capture_output=True,
            text=True, check=True).stdout.strip()
        deltas = git_deltas(repo, base_sha, head_sha)
        expect("git deltas parsed (M + A)", sorted(
            (d.status, d.size) for d in deltas),
            sorted([("M", 128), ("A", 96)]))
        # Tooling-error tier (gh-2918 rework pin): the usage contract
        # reserves exit 1 for budget breaches — a misconfigured
        # invocation (missing root/pubspec/delta file, malformed delta
        # row, unknown floor family) must exit 2 with a one-line
        # size_project_pr: message, never a raw traceback on exit 1.
        for label, baseline, delta, root in (
            (
                "missing repo root (the documented reseed-from-elsewhere repro)",
                str(floor),
                str(_write_tmp_td(td, "tier_root.tsv",
                                  "A\t100\tflutter_app/assets/models/"
                                  "smart.onx\n")),
                str(td / "no-such-root"),
            ),
            (
                "missing delta file",
                str(floor), str(td / "tier_missing.tsv"), str(td),
            ),
            (
                "malformed delta size (int() ValueError)",
                str(floor),
                str(_write_tmp_td(td, "tier_bad.tsv",
                                  "A\tnot-a-size\tlib/src/x.dart\n")),
                str(td),
            ),
            (
                "unknown floor family (domain abort)",
                str(_write_tmp_td(td, "fa-extension.tsv",
                                  "1000\tTOTAL\n")),
                str(_write_tmp_td(td, "tier_family.tsv",
                                  "A\t100\tlib/src/x.dart\n")),
                str(td),
            ),
        ):
            proc = subprocess.run(
                [sys.executable, str(Path(__file__).resolve()), "check",
                 "--baseline", baseline, "--delta-file", delta,
                 "--root", root],
                capture_output=True, text=True,
            )
            expect(f"{label}: exit", proc.returncode, 2)
            expect(f"{label}: one-line size_project_pr: message, no traceback",
                   ("size_project_pr:" in proc.stderr,
                    "Traceback" in proc.stderr),
                   (True, False))
    finally:
        shutil.rmtree(td, ignore_errors=True)

    print("selftest:", "PASS" if ok else "FAIL")
    return 0 if ok else 1


class _args:
    """Tiny argparse stand-in for selftest command calls."""

    def __init__(self, **kw):
        for k, v in kw.items():
            setattr(self, k, v)


def _write_tmp_td(td: Path, name: str, text: str) -> Path:
    p = td / name
    p.write_text(text)
    return p


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = ap.add_subparsers(dest="cmd", required=True)

    p_chk = sub.add_parser("check", help="project floors from the PR "
                                         "delta and gate them")
    p_chk.add_argument("--baseline", action="append", required=True,
                       metavar="FILE")
    p_chk.add_argument("--base", metavar="SHA")
    p_chk.add_argument("--head", metavar="SHA")
    p_chk.add_argument("--delta-file", metavar="FILE")
    p_chk.add_argument("--budget-pct", type=float, default=5.0)
    p_chk.add_argument("--forbid", action="append", default=[],
                       metavar="REGEX")
    p_chk.add_argument("--root", metavar="DIR", help="repo root override "
                       "(selftest; defaults to the working directory)")

    p_proj = sub.add_parser("project", help="materialize the projected "
                                            "manifest tree")
    p_proj.add_argument("--baseline", required=True, metavar="FILE")
    p_proj.add_argument("--delta-file", required=True, metavar="FILE")
    p_proj.add_argument("--out", required=True, metavar="DIR")
    p_proj.add_argument("--root", metavar="DIR")

    p_res = sub.add_parser("reseed", help="rewrite an EXISTING floor "
                                          "from the projected shape")
    p_res.add_argument("--baseline", required=True, metavar="FILE")
    p_res.add_argument("--delta-file", required=True, metavar="FILE")
    p_res.add_argument("--root", metavar="DIR")

    sub.add_parser("selftest", help="synthetic end-to-end assertions")

    args = ap.parse_args()
    try:
        if args.cmd == "check":
            return cmd_check(args)
        if args.cmd == "project":
            return cmd_project(args)
        if args.cmd == "reseed":
            return cmd_reseed(args)
        return selftest()
    except SystemExit as exc:
        # Deliberate domain aborts (unknown floor family, reseed over a
        # missing floor, malformed delta row) are TOOLING errors — tier
        # 2 per the usage contract: one clean size_project_pr: line on
        # stderr, exit 2. A bare `raise SystemExit(msg)` would exit 1,
        # which tier 1 reserves for real budget breaches.
        msg = exc.code
        if msg is None or isinstance(msg, int):
            raise  # argparse usage errors already carry their own code
        print(msg, file=sys.stderr)
        return 2
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        # Unhandled tooling paths (missing root/pubspec/delta file, bad
        # git access, non-integer delta size) must not escape as a raw
        # traceback on exit 1 — a misconfigured invocation is tier 2,
        # never indistinguishable from a budget breach.
        print(f"size_project_pr: tooling error: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
