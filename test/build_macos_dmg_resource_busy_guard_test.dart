// gh-2827 — why both `hdiutil create` sites in build-macos.yml must
// clean stale DMG mounts, retry, and diagnose before dying.
//
// HISTORY: on 2026-12-25 six consecutive macOS packaging attempts
// (runs 51716821153, 51731494099, 51737871039 — jobs "Build macOS
// arm64" / "Build macOS x86_64") died in seconds at the same site:
//
//     hdiutil: WARNING: 'hdiutil create -volname -format ...' is deprecated.
//     hdiutil: create failed - Resource busy      (≤ 14 ms later)
//     ##[error]Process completed with exit code 1.
//
// `hdiutil create -srcfolder` works by ATTACHING the freshly sized image
// so the folder can be copied in. That attach — and the `-ov` overwrite
// of the tmp backing file — fails with EBUSY when the host already holds
// the corresponding resource: a stale volume with the same name left
// mounted by an interrupted create (a leg timeout TERMs the runner and
// orphans diskimages-helper), or a stale attached image backing the tmp
// .dmg. The pool is ONE persistent Mac under ONE user account hosting
// three runner registrations (fa-m5/fa-m5-2/fa-m5-3), so that state
// survives between jobs: the failure persisted across DIFFERENT version
// strings ("Fa 1.0.908" at 03:55, "Fa 1.0.909" at 05:44/06:24/06:38)
// and across a ≥4 h window with no repo run in between. The step treated
// a single EBUSY as fatal: no stale-state cleanup, no retry, no
// diagnostics — while the codesign block right above it already had a
// bounded retry loop for the same class of shared-host flakiness
// (gh-1865 lineage).
//
//   AC1  The sandboxed "Package as DMG" step: (a) detaches stale
//        /Volumes/Fa… mounts and stale tmp-fa image attachments BEFORE
//        the first create attempt, (b) wraps `hdiutil create` in a
//        bounded retry loop with backoff, (c) dumps machine state
//        (df/mount/hdiutil info) before exiting non-zero.
//   AC2  The no-sandbox packaging step ("Build and package no-sandbox
//        release") — same host, same `hdiutil create` pattern, cwd
//        flutter_app/ — carries the same three protections without
//        relying on the other step having run.
//   AC3  The packaging contract is untouched: volnames, `-ov` UDRW
//        staging create, `cp -R` staging, UDZO convert, and output
//        names stay byte-identical — this ticket changes failure
//        handling only.
//
// gh-2838 (2026-12-26, run 51996893443 — and every build-macos run
// since 2026-12-25 03:25 UTC): the detach tier proved insufficient.
// All 10 create attempts died in ≤18 ms with "Resource busy" while the
// mandated dump showed a HEALTHY image table: no `/Volumes/Fa…` mount,
// `hdiutil info` listing only 6 system images (iOS simulator runtimes
// + MetalToolchain cryptex, all backing files present, root-mounted),
// no leftover `.dmg` in the workspace, and the stale-image detach
// firing 0 times in every run since it landed. The holder of the busy
// resource is invisible to `hdiutil info` — a leaked user-owned
// `diskimages-helper` from an earlier half-failed attach still holding
// this workspace's `tmp-fa*.dmg` backing path open, or an equivalent
// DiskImages2 daemon wedge — so the retry loop re-probes an unchanged
// wedged host and the dump lacks the one probe (the process table)
// that would identify it.
//
//   AC4  The retry path escalates beyond the stale detach:
//        `pkill -9 -u "$USER" -f "diskimages-helper.*$PWD"` — scoped to
//        THIS runner registration's workspace because one registration
//        runs one job at a time, so a helper whose command line
//        references this workspace is ours or an already-finished
//        job's on the same registration, never a sibling's on
//        fa-m5-2/fa-m5-3 (different `_work` trees). No blanket
//        `pkill … diskimages-helper`: that could murder a sibling
//        run's ACTIVE helper mid-create — the detach-tier hazard
//        (PRRT_kwDOTXdlLc7I3B_V) in process form.
//   AC5  The final dump includes the process table
//        (`ps aux | grep -i "diskimages-helper"`) so an
//        invisible-to-info holder becomes visible from the log alone,
//        and exhaustion fails with an explicit host-restart
//        instruction — the daemon-wedge variant is not clearable from
//        inside a job and needs the host owner.
import 'dart:io';

import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

const workflowPath = '.github/workflows/build-macos.yml';

String read(String path) => File(path).readAsStringSync();

/// Executable (comment-stripped) script text of the named step in the
/// named job — the form the runner actually executes.
String stepScript(String jobName, String stepName) {
  final jobs = loadYaml(read(workflowPath))['jobs'] as YamlMap;
  final job = jobs[jobName] as YamlMap;
  final steps = job['steps'] as YamlList? ?? YamlList();
  for (final step in steps.whereType<YamlMap>()) {
    if (step['name']?.toString() == stepName) {
      return _stripComments(step['run']?.toString() ?? '');
    }
  }
  fail('step "$stepName" not found in job "$jobName"');
}

String _stripComments(String content) => content
    .split('\n')
    .map((line) {
      final hash = line.indexOf('#');
      return hash == -1 ? line : line.substring(0, hash);
    })
    .join('\n');

final _hdiutilCreate = RegExp(r'hdiutil\s+create');
final _hdiutilDetach = RegExp(r'hdiutil\s+detach');
final _retryLoop = RegExp(r'for\s+attempt\s+in\s+1\s+2\s+3');

/// Guards shared by AC1 and AC2 — the three protections every
/// `hdiutil create` site must carry after gh-2827.
void expectHdiutilBusyHardening(String script, {required String site}) {
  final firstCreate = script.indexOf(_hdiutilCreate);
  final firstDetach = script.indexOf(_hdiutilDetach);
  expect(
    firstCreate,
    isNot(-1),
    reason: '$site: no hdiutil create found — step layout drifted',
  );
  expect(
    firstDetach,
    isNot(-1),
    reason:
        '$site: never calls `hdiutil detach` — a stale mounted '
        '"Fa …" volume (or a stale image attached from the workspace '
        'tmp-fa*.dmg backing file) makes the attach inside '
        '`hdiutil create -srcfolder` fail instantly with '
        '"Resource busy" (gh-2827, 6/6 packaging attempts dead on '
        '2026-12-25). Clean stale state instead of failing.',
  );
  expect(
    firstDetach,
    lessThan(firstCreate),
    reason:
        '$site: the first `hdiutil detach` runs AFTER the first '
        '`hdiutil create` — the gh-2827 failure class hits on the '
        'FIRST attempt of a job (the stale state predates the job), '
        'so cleanup must be proactive, not only between retries.',
  );

  // PRRT_kwDOTXdlLc7I3B_V — the cleanup must detach ONLY provably
  // stale state. The fa-m5 pool is one host under one user hosting
  // three runner registrations and the workflow concurrency gate is
  // per-ref, so two build-macos runs CAN legally overlap: a blanket
  // `/Volumes/Fa …` mount sweep would force-detach a sibling run's
  // ACTIVE volume mid-create — the fix would manufacture the very
  // busy class it exists to remove. The safe predicate is the backing
  // file: every DMG mount (and every -nomount attach) is an attached
  // disk image, so one `hdiutil info -plist` scan covers both, and an
  // image whose backing file no longer exists is stale by
  // construction (this step `rm -f`s its tmp/final .dmg files up
  // front), while a sibling's live image keeps its backing file and
  // is left alone.
  expect(
    script.contains(r"on \(\/Volumes\/Fa"),
    isFalse,
    reason:
        '$site: the cleanup sweeps `mount` output for /Volumes/Fa… '
        'and force-detaches host-global state (PRRT_kwDOTXdlLc7I3B_V '
        'class) — a concurrent build-macos run on the shared fa-m5 '
        'host can lose its ACTIVE mount mid-create. Scope the cleanup '
        'to `hdiutil info -plist` images whose backing file is gone '
        'instead; drop the mount sweep.',
  );
  expect(
    script.contains('hdiutil info -plist'),
    isTrue,
    reason:
        '$site: cleanup no longer scans `hdiutil info -plist` — '
        'attached images (mounted volumes AND -nomount attaches) are '
        'only reachable through it, and it is the only safe way to '
        'resolve a mount to its backing file for the provably-stale '
        'predicate (PRRT_kwDOTXdlLc7I3B_V).',
  );
  expect(
    script.contains('os.path.exists'),
    isTrue,
    reason:
        '$site: the image scan does not check the backing file — '
        'without the backing-file-gone predicate the cleanup cannot '
        'tell a killed-run leftover from a sibling run’s ACTIVE '
        'image, and force-detaching the latter re-introduces the '
        'cross-run busy class (PRRT_kwDOTXdlLc7I3B_V).',
  );

  expect(
    _retryLoop.hasMatch(script),
    isTrue,
    reason:
        '$site: `hdiutil create` is a bare single-attempt call — '
        'one transient EBUSY kills the whole release leg. Wrap it in '
        'a bounded retry loop with backoff (the codesign block in the '
        'same step already established the idiom: '
        '`for attempt in 1 2 3 4 5`).',
  );

  // PRRT_kwDOTXdlLc7I3CAf — pin the machine-state dump to the failure
  // branch itself. `hdiutil info`/`mount` substring checks are already
  // satisfied by the cleanup function, so they cannot see a drift
  // that deletes the dump; `df -h . || true` is unique to the dump.
  final dumpMarker = script.indexOf('::error::hdiutil create failed after');
  final dfProbe = script.indexOf('df -h . || true');
  expect(
    dumpMarker,
    isNot(-1),
    reason:
        '$site: the retry loop has no final-failure '
        '`::error::…machine state dump` marker — a exhausted-retry '
        'death would be unexplained again (the gh-2827 RCA had to '
        'guess from three logs).',
  );
  expect(
    dfProbe,
    isNot(-1),
    reason:
        '$site: the failure branch does not probe disk state '
        '(`df -h . || true` is unique to the dump) — the dump block '
        'was deleted while `hdiutil info`/`mount` substrings survived '
        'in the cleanup (PRRT_kwDOTXdlLc7I3CAf).',
  );
  expect(
    dfProbe,
    greaterThan(dumpMarker),
    reason:
        '$site: the `df` probe runs before the failure marker — the '
        'dump must live on the exit-1 branch (after all retries '
        'failed), not as loose prologue.',
  );

  // AC4 (gh-2838) — the retry path must escalate beyond the stale
  // detach: after a clean `hdiutil info` table (nothing to detach),
  // the only in-job remedy for the instant-EBUSY wedge is killing the
  // leaked user-owned `diskimages-helper` processes scoped to THIS
  // registration's workspace before the next attempt.
  final killCall = RegExp(
    r'^\s*kill_leaked_dmg_helpers\s*$',
    multiLine: true,
  ).firstMatch(script);
  expect(
    killCall,
    isNotNull,
    reason:
        '$site: no leaked-helper kill tier — run 519689343 proved '
        'the busy holder can be invisible to `hdiutil info` (leaked '
        'diskimages-helper holding the workspace tmp-fa*.dmg path '
        'open): the stale detach finds nothing, the retries re-probe '
        'the same wedged host, and the job dies. Add a '
        'kill_leaked_dmg_helpers call to the retry path '
        '(gh-2838).',
  );
  final retryEcho = script.indexOf('cleaning stale mounts and retrying');
  expect(
    retryEcho,
    isNot(-1),
    reason: '$site: retry-path echo marker drifted (gh-2827 idiom)',
  );
  expect(
    killCall!.start,
    greaterThan(retryEcho),
    reason:
        '$site: the leaked-helper kill is not on the retry path — '
        'it must run between attempts (after the stale detach), not '
        'as loose prologue, so the next attempt probes a cleaned '
        'host (gh-2838).',
  );
  // Sibling-safety (process form of PRRT_kwDOTXdlLc7I3B_V): every
  // pkill touching diskimages-helper must be pinned to THIS user AND
  // scoped to THIS registration's workspace ($PWD). A blanket
  // `pkill … diskimages-helper` could kill a sibling run's ACTIVE
  // helper mid-create on the shared fa-m5 host.
  final pkillLines = script
      .split('\n')
      .where(
        (line) => line.contains('pkill') && line.contains('diskimages-helper'),
      )
      .toList();
  expect(
    pkillLines,
    isNotEmpty,
    reason:
        '$site: no pkill of diskimages-helper — the AC4 kill tier '
        'calls it (gh-2838).',
  );
  for (final line in pkillLines) {
    expect(
      line.contains('-u "\$USER"'),
      isTrue,
      reason:
          '$site: pkill is not user-scoped (`-u "\$USER"`) — root-owned '
          'system helpers (iOS runtime / cryptex images) must never be '
          'killed from a packaging job (gh-2838)',
    );
    expect(
      line.contains('\$PWD'),
      isTrue,
      reason:
          '$site: pkill is not workspace-scoped (`.*\$PWD`) — a '
          'blanket kill could murder a sibling run\'s ACTIVE '
          'diskimages-helper mid-create on the shared fa-m5 host; one '
          'registration runs one job at a time, so scoping to this '
          'workspace is provably sibling-safe (gh-2838)',
    );
  }

  // AC5 (gh-2838) — the final dump must include the process table
  // (the holder is invisible to `hdiutil info`) and exhaustion must
  // tell the host owner what to do: the daemon-wedge variant of this
  // class survives the kill tier and needs a host restart.
  final psProbe = script.indexOf('ps aux | grep -i "diskimages-helper"');
  expect(
    psProbe,
    isNot(-1),
    reason:
        '$site: the failure dump has no process table — run '
        '519689343\'s RCA could not tell a leaked diskimages-helper '
        'from a wedged DiskImages2 daemon because the dump lacks '
        '`ps` (gh-2838).',
  );
  expect(
    psProbe,
    greaterThan(dumpMarker),
    reason:
        '$site: the ps probe runs before the failure marker — '
        'diagnostics must live on the exit-1 branch with the rest of '
        'the dump (gh-2838).',
  );
  final restartMarker = script.indexOf('::error::gh-2838');
  expect(
    restartMarker,
    isNot(-1),
    reason:
        '$site: exhausted retries emit no host-restart instruction — '
        'when the kill tier cannot clear the wedge (DiskImages2 '
        'daemon variant) the only fix is restarting the Mac, and an '
        'unattended red job must say so instead of a bare EBUSY dump '
        '(gh-2838).',
  );
  expect(
    restartMarker,
    greaterThan(dumpMarker),
    reason:
        '$site: the host-restart instruction runs before the failure '
        'marker — it belongs on the exhausted-retry branch, not in '
        'prologue (gh-2838).',
  );
}

void main() {
  test('AC1 — sandboxed "Package as DMG" cleans stale mounts, retries, '
      'diagnoses (gh-2827)', () {
    final script = stepScript('build-macos', 'Package as DMG');

    expectHdiutilBusyHardening(script, site: 'Package as DMG');

    // Proactive cleanup is an unconditional call, not only a retry-path
    // helper: a bare statement line invoking the cleanup.
    expect(
      RegExp(
        r'^\s*detach_stale_dmg_volumes\s*$',
        multiLine: true,
      ).hasMatch(script),
      isTrue,
      reason:
          'Package as DMG: the stale-volume cleanup is defined '
          'but never called before the first attempt — the gh-2827 '
          'stale mount predates the job, so an unconditional '
          '`detach_stale_dmg_volumes` call must precede the create.',
    );
  });

  test('AC2 — no-sandbox packaging site carries the same hardening '
      '(gh-2827)', () {
    final script = stepScript(
      'build-macos',
      'Build and package no-sandbox release',
    );

    expectHdiutilBusyHardening(
      script,
      site: 'Build and package no-sandbox release',
    );
    expect(
      RegExp(
        r'^\s*detach_stale_dmg_volumes\s*$',
        multiLine: true,
      ).hasMatch(script),
      isTrue,
      reason:
          'Build and package no-sandbox release: unconditional '
          'stale-volume cleanup call missing before the first '
          'attempt — this site runs in a separate step (cwd '
          'flutter_app/) and must not rely on the sandboxed step '
          'having cleaned up.',
    );
  });

  test('AC3 — packaging contract (volnames, APFS blank image + ditto '
      'staging, UDZO convert)', () {
    final dmg = stepScript('build-macos', 'Package as DMG');
    expect(
      dmg.contains('-volname "Fa \$VERSION"'),
      isTrue,
      reason:
          'sandboxed DMG volname drifted — release assets and '
          'mount naming are contract',
    );
    // gh-2843: the create invocation is no longer `-srcfolder` — it is
    // the blank-image path (`-size`, APFS, -quiet). Pin the invocation
    // itself, not a loose substring.
    expect(
      RegExp(
        r'hdiutil create -size "\$\{image_mb\}m" -fs APFS \\\s*\n\s*-volname "Fa \$VERSION" -quiet "\$TMP_DMG"',
      ).hasMatch(dmg),
      isTrue,
      reason:
          'sandboxed create lost the gh-2843 blank-image invocation '
          '(`hdiutil create -size … -fs APFS -volname … -quiet)',
    );
    expect(
      dmg.contains('-srcfolder'),
      isFalse,
      reason:
          'sandboxed create re-introduced -srcfolder — that is the '
          'gh-2843 wedged path (its internal detach stalls on '
          'CoreSimulator for ~54 s then EBUSY)',
    );
    expect(
      dmg.contains('ditto "\$DMG_STAGING/" "\$DMG_MOUNT/"'),
      isTrue,
      reason: 'sandboxed staging ditto into the mounted image drifted',
    );
    expect(
      dmg.contains('hdiutil convert "\$TMP_DMG" -format UDZO -o "\$DMG_NAME"'),
      isTrue,
      reason: 'sandboxed UDZO convert drifted',
    );
    expect(
      dmg.contains('cp -R "\$APP_PATH"'),
      isTrue,
      reason: 'sandboxed staging copy drifted',
    );

    final nosb = stepScript(
      'build-macos',
      'Build and package no-sandbox release',
    );
    expect(
      nosb.contains('-volname "Fa \$VERSION (no sandbox)"'),
      isTrue,
      reason: 'no-sandbox DMG volname drifted',
    );
    expect(
      nosb.contains('tmp-fa-nosandbox.dmg'),
      isTrue,
      reason: 'no-sandbox tmp backing file name drifted',
    );
    expect(
      RegExp(
        r'hdiutil create -size "\$\{image_mb\}m" -fs APFS \\\s*\n\s*-volname "Fa \$VERSION \(no sandbox\)" -quiet "\$NO_DMGTMP"',
      ).hasMatch(nosb),
      isTrue,
      reason: 'no-sandbox create lost the gh-2843 blank-image invocation',
    );
    expect(
      nosb.contains('-srcfolder'),
      isFalse,
      reason: 'no-sandbox create re-introduced -srcfolder (gh-2843)',
    );
    expect(
      nosb.contains('ditto dmg-staging-nosandbox/ "\$NO_DMG_MOUNT/"'),
      isTrue,
      reason: 'no-sandbox staging ditto into the mounted image drifted',
    );
    expect(
      nosb.contains('cp -R "\$APP_PATH"'),
      isTrue,
      reason: 'no-sandbox staging copy drifted',
    );
    expect(
      nosb.contains('hdiutil convert "\$NO_DMGTMP" -format UDZO -o "\$NO_DMG"'),
      isTrue,
      reason: 'no-sandbox UDZO convert drifted',
    );
  });

  test('AC6 — gh-2843: both create sites avoid -srcfolder and mount the '
      'blank image at a workspace mountpoint', () {
    for (final site in [
      'Package as DMG',
      'Build and package no-sandbox release',
    ]) {
      final script = stepScript('build-macos', site);
      expect(
        script.contains('-srcfolder'),
        isFalse,
        reason: '$site: still uses -srcfolder (gh-2843 wedge)',
      );
      expect(
        script.contains('hdiutil attach -noverify -noautoopen -nobrowse'),
        isTrue,
        reason:
            '$site: blank image is not attached at a mountpoint '
            '(gh-2843 blank-image path)',
      );
      // The detach path must be bounded and self-healing: kill only a
      // helper that holds THIS image (path-scoped), force-unmount as
      // the last resort — never a blanket helper kill.
      final helperKill = RegExp(
        r'lsof 2>/dev/null \| awk -v p="\$PWD/\$(?:TMP_DMG|NO_DMGTMP)"',
      );
      expect(
        helperKill.hasMatch(script),
        isTrue,
        reason:
            '$site: detach retry does not locate the helper holding '
            'this image by path (gh-2843)',
      );
      expect(
        script.contains('diskutil unmount force'),
        isTrue,
        reason:
            '$site: no force-unmount fallback after the detach retry '
            '(gh-2843)',
      );
      expect(
        script.contains('hdiutil convert'),
        isTrue,
        reason: '$site: convert moved out of the create helper (gh-2843)',
      );
    }
  });
}
