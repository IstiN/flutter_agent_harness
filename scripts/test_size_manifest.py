#!/usr/bin/env python3
"""UT + REG for scripts/size_manifest.py (#1431): rev-hash churn robustness.

The gate false-reds when a Flutter patch drop moves the engine renderer
artifacts (canvaskit/skwasm) under a NEW 20+hex rev dir: byte sizes stay
identical but the manifest sees brand-new heavyweight lines. These tests
pin the fix contract:

  - rev-hash rename of an existing baseline line -> UPDATE, not NEW/FAIL
    (normalization applies to BOTH the scan and the baseline load, so a
    pre-fix literal-rev baseline file migrates without a rewrite);
  - genuinely-new vendored (canvaskit/) heavyweight -> ::warning + pass;
    --strict-vendored gives the teeth back;
  - genuinely-new first-party heavyweight / over-budget growth -> FAIL;
  - the 20+hex regex does not mangle first-party paths that merely
    contain long hex names;
  - REG: an old-rev/new-rev fixture pair with the same first-party
    payload goes green end-to-end through check() on both artifact
    shapes the Pages workflow gates (zip + deploy-root directory).

Run: python3 scripts/test_size_manifest.py  (CI-wired, #1100 self-test
pattern: a gate's own red exits are fixture-tested so it cannot rot).
"""

import sys
import tempfile
import unittest
import zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import size_manifest  # noqa: E402

KB = 1024
MB = 1024 * KB
OLD_REV = "a" * 40
NEW_REV = "b" * 40


def write_rev_zip(path: Path, rev: str, extra: "dict[str, int] | None" = None):
    """Fixture: extension-zip shape — canvaskit/<rev>/ subtree + first party."""
    with zipfile.ZipFile(path, "w") as zf:
        zf.writestr(f"panel/app/canvaskit/{rev}/canvaskit.wasm", b"\0" * (7 * MB))
        zf.writestr(f"panel/app/canvaskit/{rev}/canvaskit.js", b"\0" * (90 * KB))
        zf.writestr("panel/app/main.dart.js", b"\0" * MB)
        for name, size in (extra or {}).items():
            zf.writestr(name, b"\0" * size)


class NormalizeRevPathsTest(unittest.TestCase):
    def test_rev_segment_collapses(self):
        self.assertEqual(
            size_manifest.normalize_revpaths(
                f"panel/app/canvaskit/{OLD_REV}/canvaskit.wasm"),
            "panel/app/canvaskit/<rev>/canvaskit.wasm")
        self.assertEqual(
            size_manifest.normalize_revpaths(OLD_REV), "<rev>")
        self.assertEqual(
            size_manifest.normalize_revpaths(
                f"canvaskit/{NEW_REV.upper()}/chromium/canvaskit.wasm"),
            "canvaskit/<rev>/chromium/canvaskit.wasm")

    def test_idempotent(self):
        once = size_manifest.normalize_revpaths(
            f"panel/app/canvaskit/{OLD_REV}/skwasm.wasm")
        self.assertEqual(size_manifest.normalize_revpaths(once), once)

    def test_first_party_paths_not_mangled(self):
        # Hex is only PART of the segment, or the segment is shorter than
        # 20 chars, or it is not pure hex — none of these may change.
        for path in [
            "assets/icon_aaaaaaaaaaaaaaaaaaa.png",        # 17-hex segment
            "assets/sha_aaaaaaaaaaaaaaaaaaaa.bin",        # hex-prefixed name
            "bin/a.bin",
            "panel/app/canvaskit/canvaskit.wasm",         # no rev dir
            "vendor/interpreters/pyodide.asm.wasm",
        ]:
            self.assertEqual(size_manifest.normalize_revpaths(path), path,
                             f"mangled first-party path: {path}")


class RevChurnGateTest(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.td = Path(self._tmp.name)

    def seed_baseline(self) -> Path:
        base = self.td / "base.tsv"
        write_rev_zip(self.td / "art.zip", OLD_REV)
        self.assertEqual(
            size_manifest.check(self.td / "art.zip", base, 5.0,
                                init_if_missing=True), 0)
        return base

    def test_rev_rename_is_update_not_new(self):
        base = self.seed_baseline()
        write_rev_zip(self.td / "art.zip", NEW_REV)
        self.assertEqual(size_manifest.check(self.td / "art.zip", base, 5.0), 0)

    def test_literal_rev_baseline_migrates_on_load(self):
        # Pre-fix baselines carry the literal 40-hex dir; normalization at
        # load must match them against the new-rev scan (no file rewrite).
        base = self.td / "literal.tsv"
        base.write_text(
            f"{7 * MB}\tpanel/app/canvaskit/{OLD_REV}/canvaskit.wasm\n"
            f"{90 * KB}\tpanel/app/canvaskit/{OLD_REV}/canvaskit.js\n"
            f"{MB}\tpanel/app/main.dart.js\n"
            f"{7 * MB + 90 * KB + MB}\tTOTAL\n")
        write_rev_zip(self.td / "art.zip", NEW_REV)
        self.assertEqual(size_manifest.check(self.td / "art.zip", base, 5.0), 0)

    def test_ballooning_renderer_update_still_reports(self):
        # Normalization must not blind the gate: a rev bump that genuinely
        # balloons the renderer is still visible as a (vendored) breach.
        base = self.seed_baseline()
        write_rev_zip(self.td / "art.zip", NEW_REV,
                      {f"panel/app/canvaskit/{NEW_REV}/canvaskit.wasm":
                       7 * MB + MB})
        out = size_manifest.check(self.td / "art.zip", base, 5.0)
        self.assertEqual(out, 0)  # vendored -> warning, not a red

    def test_new_vendored_heavyweight_warns_and_passes(self):
        base = self.seed_baseline()
        write_rev_zip(self.td / "art.zip", NEW_REV,
                      {f"panel/app/canvaskit/{NEW_REV}/skwasm_new.wasm":
                       6 * MB})
        self.assertEqual(size_manifest.check(self.td / "art.zip", base, 5.0), 0)

    def test_strict_vendored_gates_the_same_file(self):
        base = self.seed_baseline()
        write_rev_zip(self.td / "art.zip", NEW_REV,
                      {f"panel/app/canvaskit/{NEW_REV}/skwasm_new.wasm":
                       6 * MB})
        self.assertEqual(
            size_manifest.check(self.td / "art.zip", base, 5.0,
                                strict_vendored=True), 1)

    def test_new_first_party_heavyweight_still_fails(self):
        base = self.seed_baseline()
        write_rev_zip(self.td / "art.zip", NEW_REV,
                      {"panel/app/heavy/new.bin": 6 * MB})
        self.assertEqual(size_manifest.check(self.td / "art.zip", base, 5.0), 1)

    def test_first_party_over_budget_growth_still_fails(self):
        base = self.seed_baseline()
        write_rev_zip(self.td / "art.zip", NEW_REV,
                      {"panel/app/main.dart.js": MB + MB // 10})  # +10%
        self.assertEqual(size_manifest.check(self.td / "art.zip", base, 5.0), 1)

    def test_vendored_only_total_jump_does_not_gate(self):
        # TOTAL includes engine bytes; the budget compares the first-party
        # TOTAL, so a vendored-only payload jump cannot redden the job.
        base = self.seed_baseline()
        write_rev_zip(self.td / "art.zip", NEW_REV,
                      {f"panel/app/canvaskit/{NEW_REV}/skwasm_new.wasm":
                       6 * MB})  # ~+75% raw TOTAL, +0 first-party
        self.assertEqual(size_manifest.check(self.td / "art.zip", base, 5.0), 0)


class PagesDryPathTest(unittest.TestCase):
    """REG (#1431): old-rev/new-rev pair, same first-party payload, green
    end-to-end through the exact invocation shape the Pages workflow uses
    (deploy-root directory artifact + committed baseline file)."""

    def test_deploy_root_dir_pair_is_green(self):
        with tempfile.TemporaryDirectory() as td:
            td = Path(td)
            baseline = td / "web-app.tsv"
            for rev in (OLD_REV, NEW_REV):
                app = td / f"app-{rev[:4]}"
                ck = app / "canvaskit" / rev
                ck.mkdir(parents=True)
                (ck / "canvaskit.wasm").write_bytes(b"\0" * (7 * MB))
                (app / "main.dart.js").write_bytes(b"\0" * MB)
                want = 0
                if baseline.exists():
                    want = size_manifest.check(app, baseline, 5.0)
                else:
                    want = size_manifest.check(app, baseline, 5.0,
                                               init_if_missing=True)
                self.assertEqual(want, 0, f"rev {rev[:8]}… must not red the gate")

    def test_manifest_names_are_normalized(self):
        with tempfile.TemporaryDirectory() as td:
            td = Path(td)
            art = td / "art.zip"
            write_rev_zip(art, OLD_REV)
            manifest = size_manifest.build_manifest(art, size_manifest.MIN_BYTES)
            self.assertIn("panel/app/canvaskit/<rev>/canvaskit.wasm", manifest)
            self.assertNotIn(
                f"panel/app/canvaskit/{OLD_REV}/canvaskit.wasm", manifest)
            self.assertIn("TOTAL", manifest)


class IosFaBaselineRatchetTest(unittest.TestCase):
    """REG (gh-2073): the committed fa-ios.tsv floor must accept the
    shipped iOS asset-catalog shape.

    gh-2073: PR #2063 (Fa 2 / Squircle-V2 brand mark) deliberately rewrote
    every AppIcon.appiconset PNG ~3-5x bigger, so actool's compiled
    Payload/Runner.app/Assets.car jumped 82008 -> 221944 bytes (+170.6%)
    and the testflight leg reds on the +5% per-line budget. The ratchet's
    own escape hatch for intentional growth is a baseline re-seed; this
    test pins the ack end-to-end: a synthetic IPA carrying the observed
    v1.0.697 manifest shape (every committed baseline row, with the
    observed Assets.car bytes and the matching TOTAL delta) must pass
    through the exact invocation shape the build-mobile workflow uses
    (committed baseline + the --forbid deny-list).
    """

    OBSERVED_ASSETS_CAR = 221944  # v1.0.697 actool output (gh-2073 run log)
    ASSETS_CAR = "Payload/Runner.app/Assets.car"

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.td = Path(self._tmp.name)

    def load_committed_baseline(self) -> tuple[Path, "dict[str, int]"]:
        baseline_path = (Path(__file__).resolve().parent
                         / "size_budget" / "fa-ios.tsv")
        return baseline_path, size_manifest.load_baseline(baseline_path)

    def write_shipped_shape_zip(self, path: Path, baseline: "dict[str, int]"):
        """Fixture: the fa.ipa shape the failing run actually produced —
        every committed baseline row with Assets.car swapped to the
        observed bytes. TOTAL is synthesized by the gate from the scan."""
        rows = {name: size for name, size in baseline.items()
                if name != "TOTAL"}
        rows[self.ASSETS_CAR] = self.OBSERVED_ASSETS_CAR
        with zipfile.ZipFile(path, "w") as zf:
            for name, size in rows.items():
                zf.writestr(name, b"\0" * size)

    def test_committed_floor_accepts_shipped_shape(self):
        baseline_path, baseline = self.load_committed_baseline()
        artifact = Path(self.td) / "fa.ipa"
        self.write_shipped_shape_zip(artifact, baseline)
        self.assertEqual(
            size_manifest.check(
                artifact, baseline_path, 5.0,
                forbid=[r"^Symbols/", r"coach_anny\.glb$"]),
            0, "the committed fa-ios.tsv floor must accept the shipped "
               "Assets.car shape — re-seed the floor when growth is "
               "intentional (gh-2073)")

    def test_floor_was_reseeded_to_observed_brand_mark(self):
        baseline_path, baseline = self.load_committed_baseline()
        self.assertGreaterEqual(
            baseline[self.ASSETS_CAR], self.OBSERVED_ASSETS_CAR,
            f"{baseline_path}: the Assets.car floor still carries the "
            f"pre-Fa2 {baseline[self.ASSETS_CAR]} bytes; the Squircle-V2 "
            f"brand mark compiles to {self.OBSERVED_ASSETS_CAR} — re-seed "
            "the floor (intentional-growth ack, gh-2073)")


class IosFaVoiceOnxRatchetTest(unittest.TestCase):
    """REG (gh-2826): the committed fa-ios.tsv floor must accept the
    voice2voice (gh-2813) iOS shape — real ONNX Runtime + Silero VAD.

    gh-2826: commit 26946bb deliberately added onnxruntime-c/-objc 1.23.0
    (static pod -> links into the Runner executable, 10178400 -> 28815088
    bytes, +183.1%) plus the silero_vad.onnx VAD model asset (2327524
    bytes, NEW row); the daily-publish testflight leg reds on the +5%
    per-line / TOTAL-1P budget ("Size manifest ratchet + wasm keep-set").
    The ratchet's own escape hatch for intentional growth is a baseline
    re-seed; this test pins the ack end-to-end: a synthetic IPA carrying
    the observed gh-2826 manifest shape must pass through the exact
    invocation shape the build-mobile workflow uses (committed baseline +
    the --forbid deny-list), including the owner-directive wasm keep-set
    grep over the emitted manifest (python/qjs/coreutils/lua).
    """

    RUNNER = "Payload/Runner.app/Runner"
    APP = "Payload/Runner.app/Frameworks/App.framework/App"
    SILERO = ("Payload/Runner.app/Frameworks/App.framework/"
              "flutter_assets/assets/models/silero_vad.onnx")
    # Observed fa.ipa manifest, run 51731489696 (gh-2826 failing log).
    OBSERVED_RUNNER = 28815088
    OBSERVED_APP = 32992992
    OBSERVED_SILERO = 2327524
    OBSERVED_TOTAL = 149863062
    WASM_KEEP_SET = (
        "flutter_assets/assets/wasm/python.wasm",
        "flutter_assets/assets/wasm/qjs.wasm",
        "flutter_assets/assets/wasm/coreutils.wasm",
        "flutter_assets/assets/wasm/lua.wasm",
    )

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.td = Path(self._tmp.name)

    def load_committed_baseline(self) -> tuple[Path, "dict[str, int]"]:
        baseline_path = (Path(__file__).resolve().parent
                         / "size_budget" / "fa-ios.tsv")
        return baseline_path, size_manifest.load_baseline(baseline_path)

    def write_shipped_shape_zip(self, path: Path, baseline: "dict[str, int]"):
        """Fixture: the fa.ipa shape the failing run actually produced —
        every committed baseline row with Runner/App swapped to the
        observed bytes and silero_vad.onnx added at the observed size.
        TOTAL is synthesized by the gate from the scan."""
        rows = {name: size for name, size in baseline.items()
                if name != "TOTAL"}
        rows[self.RUNNER] = self.OBSERVED_RUNNER
        rows[self.APP] = self.OBSERVED_APP
        rows[self.SILERO] = self.OBSERVED_SILERO
        with zipfile.ZipFile(path, "w") as zf:
            for name, size in rows.items():
                zf.writestr(name, b"\0" * size)

    def test_committed_floor_accepts_voice_onx_shape(self):
        baseline_path, baseline = self.load_committed_baseline()
        artifact = self.td / "fa.ipa"
        self.write_shipped_shape_zip(artifact, baseline)
        self.assertEqual(
            size_manifest.check(
                artifact, baseline_path, 5.0,
                forbid=[r"^Symbols/", r"coach_anny\.glb$"]),
            0, "the committed fa-ios.tsv floor must accept the voice2voice "
               "ONNX Runtime + Silero VAD shape — re-seed the floor when "
               "growth is intentional (gh-2826)")
        # Step parity: the wasm keep-set grep runs over the emitted
        # manifest (owner directive, #1331) — every asset must be there.
        manifest = size_manifest.build_manifest(
            artifact, size_manifest.MIN_BYTES)
        for asset in self.WASM_KEEP_SET:
            self.assertTrue(
                any(name.endswith(asset) for name in manifest),
                f"{asset} missing from the emitted manifest — the js-apps "
                "WASM runtime must always ship (owner directive, #1331)")

    def test_floor_was_reseeded_to_voice_onx_shape(self):
        # The gh-3194 reseed (the gh-2875 native-assets refresh, real
        # artifact of run 53253795843) moved the floor's Runner BELOW
        # the gh-2826 observation (28815088 -> 28808608): the pin
        # travels with the floor, exact for the rows it tracks. The
        # gh-2826 one-way ack stays covered by
        # test_committed_floor_accepts_voice_onx_shape (a floor that
        # regresses >5% under the gh-2826 shape still reds there).
        baseline_path, baseline = self.load_committed_baseline()
        self.assertEqual(
            baseline[self.RUNNER], 28808608,
            f"{baseline_path}: the Runner floor {baseline[self.RUNNER]} "
            f"drifted from the gh-3194 reseed shape (28808608, the "
            f"real artifact of run 53253795843 — the gh-2826 shape "
            f"itself stays accepted at {self.OBSERVED_RUNNER})")
        self.assertIn(self.SILERO, baseline,
                      f"{baseline_path}: silero_vad.onnx missing from the "
                      "floor — the VAD model asset ships in flutter_assets "
                      "(gh-2826)")
        self.assertEqual(
            baseline[self.SILERO], self.OBSERVED_SILERO,
            f"{baseline_path}: silero_vad.onnx {baseline[self.SILERO]} "
            f"!= the shipped {self.OBSERVED_SILERO} (gh-2826, unchanged "
            "by the gh-3194 reseed)")
        self.assertEqual(
            baseline["TOTAL"], 160129377,
            f"{baseline_path}: TOTAL floor {baseline['TOTAL']} != the "
            "gh-3194 reseed shape 160129377 (run 53253795843; the "
            f"gh-2826 voice shape {self.OBSERVED_TOTAL} stays accepted "
            "via the sibling acceptance test)")


class MacosFaVoiceOnxRatchetTest(unittest.TestCase):
    """REG (gh-2846): the committed fa-macos-<arch>.tsv floors must accept
    the voice2voice (onnxruntime_v2 plugin) macOS shape — the dynamic
    libonnxruntime dylib + the Silero VAD model asset.

    gh-2846: v1.0.917 build-macos failed "Size manifest + budget gate
    (mac zip)" on BOTH arches (run 52239103490): the onnxruntime_v2
    Flutter plugin (voice2voice Silero VAD, gh-2813 lineage) bundles its
    native runtime as Fa.app/Contents/Frameworks/libonnxruntime.1.21.0.dylib
    (arm64 31679008 / x64 35866048 bytes, NEW rows) next to the
    silero_vad.onnx VAD model asset (2327524, NEW row below the 5% share).
    The committed floors still predate the voice shape (last green gate
    v1.0.907, TOTAL 80082680), so NEW-line > 5% + TOTAL-1P +43.8%/+47.4%
    fail the gate, the macOS app set never lands, and the gh-2718 release
    gate reds on the published mac-less release. The ratchet's documented
    intentional-growth escape hatch is a baseline reseed (gh-2826
    precedent); this test pins the ack end-to-end: synthetic mac zips
    carrying the observed v1.0.917 manifest shape must pass through the
    EXACT invocation shape build-macos.yml uses (committed baseline +
    --init-if-missing, no --forbid on the mac zip gate), and the committed
    floors must carry the reseeded rows. Also pins the #1096 size-diet
    regrowth guard: the reseeded floor must not re-admit the evicted
    wasm/interpreter payload (regrowth fails as a NEW line > 5%).
    """

    APP = "Fa.app/Contents/Frameworks/App.framework/Versions/A/App"
    DYLIB = "Fa.app/Contents/Frameworks/libonnxruntime.1.21.0.dylib"
    SILERO = ("Fa.app/Contents/Frameworks/App.framework/Versions/A/"
              "Resources/flutter_assets/assets/models/silero_vad.onnx")
    # Observed v1.0.917 manifests, run 52239103490 (gh-2846 failing log):
    # baseline_arch -> (dylib, silero, app, total). MacOS/Fa also moved
    # (+0.65%, within budget) and is NOT pinned here.
    OBSERVED = {
        "arm64": {
            "dylib": 31679008, "silero": 2327524,
            "app": 29912160, "total": 115035663,
        },
        "x64": {
            "dylib": 35866048, "silero": 2327524,
            "app": 30776256, "total": 121980767,
        },
    }
    # #1096 size diet (build-macos.yml gate comment): the evicted payload
    # must stay evicted — regrowth fails as a NEW line > 5% of TOTAL.
    DIET_EVICTED = (
        "Fa.app/Contents/Frameworks/wasm_run_flutter.framework/",
        "Fa.app/Contents/Frameworks/App.framework/Versions/A/Resources/"
        "flutter_assets/assets/wasm/",
    )

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.td = Path(self._tmp.name)

    def baseline_path(self, arch: str) -> Path:
        return (Path(__file__).resolve().parent
                / "size_budget" / f"fa-macos-{arch}.tsv")

    def write_shipped_shape_zip(self, path: Path, arch: str):
        """Fixture: the Fa.app zip shape the failing run actually produced
        — every committed baseline row with App swapped to the observed
        bytes and the voice-onx rows added at the observed sizes. TOTAL is
        synthesized by the gate from the scan."""
        baseline = size_manifest.load_baseline(self.baseline_path(arch))
        observed = self.OBSERVED[arch]
        rows = {name: size for name, size in baseline.items()
                if name != "TOTAL"}
        rows[self.APP] = observed["app"]
        rows[self.DYLIB] = observed["dylib"]
        rows[self.SILERO] = observed["silero"]
        with zipfile.ZipFile(path, "w") as zf:
            for name, size in rows.items():
                zf.writestr(name, b"\0" * size)

    def test_committed_floor_accepts_voice_onx_shape(self):
        for arch in ("arm64", "x64"):
            with self.subTest(arch=arch):
                artifact = self.td / f"fa-macos-{arch}-shape.zip"
                self.write_shipped_shape_zip(artifact, arch)
                # Exact build-macos.yml "Size manifest + budget gate (mac
                # zip)" invocation: baseline + --init-if-missing, no
                # --forbid deny-list on the mac gate.
                self.assertEqual(
                    size_manifest.check(
                        artifact, self.baseline_path(arch), 5.0,
                        init_if_missing=True),
                    0, "the committed fa-macos floor must accept the "
                       "voice2voice ONNX Runtime + Silero VAD shape — "
                       "re-seed the floor when growth is intentional "
                       "(gh-2826 precedent, gh-2846)")

    def test_floor_was_reseeded_to_voice_onx_shape(self):
        for arch in ("arm64", "x64"):
            observed = self.OBSERVED[arch]
            with self.subTest(arch=arch):
                baseline = size_manifest.load_baseline(
                    self.baseline_path(arch))
                self.assertIn(self.DYLIB, baseline,
                              f"{self.baseline_path(arch)}: "
                              f"libonnxruntime dylib missing from the floor "
                              "— the onnxruntime_v2 plugin bundles it into "
                              "Fa.app/Contents/Frameworks (gh-2846)")
                self.assertGreaterEqual(
                    baseline[self.DYLIB], observed["dylib"],
                    f"{self.baseline_path(arch)}: the dylib floor "
                    f"{baseline.get(self.DYLIB)} predates the observed "
                    f"{observed['dylib']} bytes (gh-2846)")
                self.assertIn(self.SILERO, baseline,
                              f"{self.baseline_path(arch)}: silero_vad.onnx "
                              "missing from the floor — the VAD model asset "
                              "ships in flutter_assets (gh-2846)")
                self.assertGreaterEqual(
                    baseline["TOTAL"], observed["total"],
                    f"{self.baseline_path(arch)}: TOTAL floor "
                    f"{baseline['TOTAL']} predates the observed voice-onx "
                    f"shape {observed['total']} (gh-2846)")

    def test_floor_keeps_1096_size_diet_evictions(self):
        for arch in ("arm64", "x64"):
            with self.subTest(arch=arch):
                baseline = size_manifest.load_baseline(
                    self.baseline_path(arch))
                for name in baseline:
                    if name == "TOTAL":
                        continue
                    for evicted in self.DIET_EVICTED:
                        self.assertFalse(
                            name.startswith(evicted),
                            f"{self.baseline_path(arch)}: reseeded floor "
                            f"re-admits #1096-diet-evicted row {name} — the "
                            "wasm/interpreter payload must stay evicted "
                            "(regrowth fails as a NEW line > 5%)")


if __name__ == "__main__":
    unittest.main(verbosity=2)
