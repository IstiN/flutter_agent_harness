// gh-2635 — the chrome E2E for AC1/AC7 of the Files = Drive wiring
// (gh-2631 leg 2/2): the REAL web persistence layer in a REAL Chrome.
//
// Nothing here is a stand-in: the fixture page loads the production
// IndexedDB helpers (`flutter_app/web/fs_store.js` + `drive_store.js`,
// copied into the served bundle at build time) and a dart2js-compiled
// entry (test/browser_ext/fixture/drive_web/main.dart) that wires the
// production Dart stack — `IdbFsSnapshotStore` + `PersistentWebExecutionEnv`
// (the sandbox FS mirror that survives reloads) + `IdbDriveSyncStore` (the
// CAS snapshot store shared by browser tabs) + SDK `DriveSyncEngine` (lazy)
// + `HydratingEnv` — exactly the composition `DriveSyncWiring._buildStack`
// builds at boot (engine env = the persistent inner env, whole-sandbox
// mount). Only the REMOTE side is scripted: an in-bundle `DriveSyncProvider`
// backed by localStorage (per-origin, shared by tabs, survives reloads —
// the honest stand-in for the extension's remote drive, the same shape the
// IT suite's LazyFakeProvider models). Engine semantics stay with IT-DEV-*;
// this suite covers the web persistence layer those tests cannot reach:
//
//   AC1: a device write appears on ANOTHER device (separate storage
//        namespace = separate device IndexedDB databases, one shared
//        remote) as a cloud-only placeholder with cloud geometry and ZERO
//        downloads; the first read hydrates exactly once, the second read
//        is local — through real IndexedDB, end to end.
//   AC7: placeholder geometry survives a real page reload; a hydration
//        interrupted by a reload recovers typed — the CAS store never
//        advances mid-hydration, no half-written bytes ever exist at rest,
//        and the fresh process hydrates the complete content once.
//   CAS: the real IndexedDB compare-and-swap rejects a stale writer with
//        the typed `DriveStoreConcurrencyException` and a correct retry
//        succeeds (the store JS rejects inside one readwrite transaction).
//
// Reloads are real `Page.reload` navigations driven over CDP: the page's
// Dart isolate dies and a fresh one restores from the device databases —
// the exact reload path `flutter test --platform chrome` cannot exercise.
//
// Requires a GUI-capable runner (HeadlessChrome; the sandbox legs run
// D-Bus-less and this suite fails there — the `browser-ext` tag keeps it in
// the browser-ext.yml workflow's Chrome-for-Testing leg and out of every
// other suite). The bundle compiles lazily in setUpAll and is reused while
// newer than its enumerated inputs — that list is a SUBSET of the compiled
// closure (the fixture entry imports the whole SDK barrel), so a
// non-enumerated SDK edit does not trigger a local rebuild: force one with
// `FAH_DRIVE_E2E_FORCE_BUILD=1`. No Chrome → loud ChromeLaunchException,
// like the rest of test/browser_ext/.
@Tags(['integration', 'browser-ext'])
@TestOn('vm')
@Timeout(Duration(minutes: 12))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import 'chrome_driver.dart';

HeadlessChrome? _chrome;
FixtureServer? _fixture;

HeadlessChrome get chrome => _chrome!;
FixtureServer get fixture => _fixture!;

/// The bundle output dir: gitignored, rebuilt when any input is newer.
final String bundleDir = '.dart_tool/drive_e2e_bundle';

/// Tabs: tab 1 hosts the writing device side (A / B-writer / E scenarios),
/// tab 2 the reading device (B-reader / C / D). Same Chrome profile → same
/// origin → the scripted remote (localStorage) is shared while the
/// per-namespace IndexedDB device databases stay separate.
late _Tab _tab1;
late _Tab _tab2;

void main() {
  setUpAll(() async {
    await _buildBundle();
    _fixture = FixtureServer(bundleDir);
    await _fixture!.start();
    _chrome = await HeadlessChrome.launch();
    _tab1 = await _Tab.open(chrome, fixture.url);
    _tab2 = await _Tab.open(chrome, fixture.url);
    await _waitBooted(_tab1);
    await _waitBooted(_tab2);
  });

  tearDownAll(() async {
    await _chrome?.dispose();
    await _fixture?.stop();
  });

  Future<void> signIn(_Tab tab, String namespace, String deviceId) async {
    await _op(tab, {'op': 'init', 'namespace': namespace});
    await _op(tab, {
      'op': 'signIn',
      'tenant': 'tenant-e2e',
      'subject': 'subject-e2e',
      'deviceId': deviceId,
    });
  }

  test('AC7 write path: flush → reload keeps bytes, geometry and the CAS '
      'revision; a local read after reload downloads nothing', () async {
    await signIn(_tab1, 'e2e-dev-a', 'device-a');
    await _op(_tab1, {
      'op': 'write',
      'path': '/memory/x.md',
      'text': 'hello drive',
    });
    final flushed = await _op(_tab1, {'op': 'flush'});
    expect(flushed['pending'], 0, reason: 'flush drains the capture queue');
    expect(flushed['uploads'], 1, reason: 'the write uploaded exactly once');

    final before = await _op(_tab1, {'op': 'state'});
    final rowBefore = _row(before, '/drive/memory/x.md');
    expect(rowBefore['status'], 'synced');
    expect(rowBefore['contentLocal'], true);
    expect(rowBefore['size'], 'hello drive'.length);
    final revisionBefore = before['storageRevision'];
    expect(revisionBefore, greaterThan(0));

    // Real page reload: the Dart isolate dies, the fresh process restores
    // the sandbox bytes (fs store) and the sync snapshot (drive store).
    await _reloadTab(_tab1);
    await signIn(_tab1, 'e2e-dev-a', 'device-a');

    final after = await _op(_tab1, {'op': 'state'});
    expect(
      after['storageRevision'],
      revisionBefore,
      reason: 'the CAS record persists across reloads — never resets',
    );
    final rowAfter = _row(after, '/drive/memory/x.md');
    expect(rowAfter['status'], rowBefore['status']);
    expect(rowAfter['contentLocal'], true);
    expect(rowAfter['size'], rowBefore['size']);
    expect(rowAfter['remoteRevision'], rowBefore['remoteRevision']);
    expect(rowAfter['localRevision'], rowBefore['localRevision']);
    expect(
      (await _op(_tab1, {
        'op': 'innerExists',
        'path': '/memory/x.md',
      }))['exists'],
      isTrue,
      reason: 'the sandbox bytes survive the reload via the fs store',
    );

    final read = await _op(_tab1, {'op': 'read', 'path': '/memory/x.md'});
    expect(read['ok'], isTrue, reason: '${read['error']}');
    expect(read['text'], 'hello drive');
    expect(
      (await _op(_tab1, {'op': 'state'}))['downloads'],
      0,
      reason: 'local bytes — no download',
    );
  });

  test('AC1 IT-DEV-1 mirror: device B pulls a cloud-only placeholder over '
      'real IndexedDB and hydrates on read exactly once', () async {
    // Device A (tab 1, its own storage namespace) writes and flushes to
    // the shared remote.
    await signIn(_tab1, 'e2e-it1-a', 'device-a');
    await _op(_tab1, {
      'op': 'write',
      'path': '/memory/it1.md',
      'text': 'cross device payload',
    });
    await _op(_tab1, {'op': 'flush'});

    // Device B (tab 2, a DIFFERENT namespace = separate device databases,
    // same remote) pulls: placeholder with cloud geometry, zero downloads.
    await signIn(_tab2, 'e2e-it1-b', 'device-b');
    final pulled = await _op(_tab2, {'op': 'pull'});
    final placeholder = _row(pulled, '/drive/memory/it1.md');
    expect(placeholder['status'], 'cloudOnly');
    expect(placeholder['contentLocal'], false);
    expect(placeholder['size'], 'cross device payload'.length);
    expect(placeholder['remoteRevision'], 'r1');
    expect(pulled['downloads'], 0, reason: 'I2: pull is metadata-only');

    // The Files listing presents the placeholder without bytes (AC1).
    final listed = await _op(_tab2, {'op': 'list', 'path': '/memory'});
    final entry = _entries(listed).firstWhere((e) => e['name'] == 'it1.md');
    expect(entry['size'], 'cross device payload'.length);
    expect((await _op(_tab2, {'op': 'state'}))['downloads'], 0);

    // First read hydrates exactly once; the second read stays local.
    final read = await _op(_tab2, {'op': 'read', 'path': '/memory/it1.md'});
    expect(read['ok'], isTrue, reason: '${read['error']}');
    expect(read['text'], 'cross device payload');
    final again = await _op(_tab2, {'op': 'read', 'path': '/memory/it1.md'});
    expect(again['text'], 'cross device payload');
    final state = await _op(_tab2, {'op': 'state'});
    expect(state['downloads'], 1, reason: 'AC1: hydrated exactly once');
    expect(_row(state, '/drive/memory/it1.md')['contentLocal'], true);
    expect(_row(state, '/drive/memory/it1.md')['status'], 'synced');
  });

  test('AC7 placeholder across reload: geometry intact in the drive store, '
      'the fresh process hydrates once on read', () async {
    // The writer (tab 1) flushes the file to the shared remote.
    await signIn(_tab1, 'e2e-reload-writer', 'device-c-writer');
    await _op(_tab1, {
      'op': 'write',
      'path': '/memory/reload.md',
      'text': 'placeholder survives',
    });
    await _op(_tab1, {'op': 'flush'});

    // The reader (tab 2) pulls: cloud-only placeholder, no bytes.
    await signIn(_tab2, 'e2e-reload', 'device-c');
    final pulled = await _op(_tab2, {'op': 'pull'});
    final placeholder = _row(pulled, '/drive/memory/reload.md');
    expect(placeholder['status'], 'cloudOnly');
    expect(placeholder['contentLocal'], false);
    final revision = pulled['storageRevision'];

    // Reload BEFORE any read: the placeholder must survive intact.
    await _reloadTab(_tab2);
    await signIn(_tab2, 'e2e-reload', 'device-c');

    final state = await _op(_tab2, {'op': 'state'});
    expect(state['storageRevision'], revision);
    final after = _row(state, '/drive/memory/reload.md');
    expect(after['status'], 'cloudOnly');
    expect(after['contentLocal'], false);
    expect(after['size'], 'placeholder survives'.length);
    expect(after['remoteRevision'], placeholder['remoteRevision']);
    expect(
      (await _op(_tab2, {
        'op': 'innerExists',
        'path': '/memory/reload.md',
      }))['exists'],
      isFalse,
      reason: 'a placeholder has no local bytes after the reload',
    );
    final listed = await _op(_tab2, {'op': 'list', 'path': '/memory'});
    final entry = _entries(listed).firstWhere((e) => e['name'] == 'reload.md');
    expect(entry['size'], 'placeholder survives'.length);

    // The fresh process hydrates once — the previous process's counters
    // died with the page, this download is the fresh one.
    final read = await _op(_tab2, {'op': 'read', 'path': '/memory/reload.md'});
    expect(read['ok'], isTrue, reason: '${read['error']}');
    expect(read['text'], 'placeholder survives');
    expect((await _op(_tab2, {'op': 'state'}))['downloads'], 1);
  });

  test('AC7 mid-hydration reload: typed recovery, the CAS record never '
      'advances, no half-written bytes at rest', () async {
    await signIn(_tab1, 'e2e-torn-writer', 'device-d-writer');
    await _op(_tab1, {
      'op': 'write',
      'path': '/memory/torn.md',
      'text': 'complete and intact bytes',
    });
    await _op(_tab1, {'op': 'flush'});

    await signIn(_tab2, 'e2e-torn', 'device-d');
    await _op(_tab2, {'op': 'pull'});
    final before = await _op(_tab2, {'op': 'state'});
    final placeholder = _row(before, '/drive/memory/torn.md');
    expect(placeholder['contentLocal'], false);

    // Hydration starts and hangs inside the scripted download (the gate),
    // bytes half-way — then the page REALLY reloads under it.
    await _op(_tab2, {'op': 'blockDownloads'});
    final started = await _op(_tab2, {
      'op': 'readNoWait',
      'path': '/memory/torn.md',
    });
    expect(started['started'], isTrue);
    await pollUntil(
      () async => (await _op(_tab2, {'op': 'state'}))['downloads'] == 1,
      (ok) => ok,
      description: 'the download to enter the provider gate',
    );
    final mid = await _op(_tab2, {'op': 'state'});
    expect(_row(mid, '/drive/memory/torn.md')['contentLocal'], false);
    expect(
      (await _op(_tab2, {
        'op': 'innerExists',
        'path': '/memory/torn.md',
      }))['exists'],
      isFalse,
      reason: 'nothing is written before the download completes',
    );
    expect(mid['storageRevision'], before['storageRevision']);

    await _reloadTab(_tab2); // the in-flight hydration dies with the isolate
    await signIn(_tab2, 'e2e-torn', 'device-d');

    // Typed recovery: the store row is still the placeholder (the CAS
    // record never advanced mid-hydration), no partial bytes exist, and
    // the fresh process hydrates the COMPLETE content exactly once.
    final recovered = await _op(_tab2, {'op': 'state'});
    expect(
      recovered['storageRevision'],
      before['storageRevision'],
      reason: 'the interrupted hydration never saved',
    );
    final state0 = _row(recovered, '/drive/memory/torn.md');
    expect(state0['status'], 'cloudOnly');
    expect(state0['contentLocal'], false);
    expect(
      (await _op(_tab2, {
        'op': 'innerExists',
        'path': '/memory/torn.md',
      }))['exists'],
      isFalse,
      reason: 'no half-written bytes at rest after the reload',
    );

    final read = await _op(_tab2, {'op': 'read', 'path': '/memory/torn.md'});
    expect(read['ok'], isTrue, reason: '${read['error']}');
    expect(
      read['text'],
      'complete and intact bytes',
      reason: 'recovery hydrates the complete content, never a prefix',
    );
    final state = await _op(_tab2, {'op': 'state'});
    expect(
      state['downloads'],
      1,
      reason: 'the fresh process downloads exactly once',
    );
    expect(_row(state, '/drive/memory/torn.md')['contentLocal'], true);
    expect(
      _row(state, '/drive/memory/torn.md')['remoteRevision'],
      placeholder['remoteRevision'],
    );
    final again = await _op(_tab2, {'op': 'read', 'path': '/memory/torn.md'});
    expect(again['text'], 'complete and intact bytes');
    expect((await _op(_tab2, {'op': 'state'}))['downloads'], 1);
  });

  test('the real IndexedDB CAS rejects a stale writer typed and a correct '
      'retry succeeds', () async {
    await signIn(_tab1, 'e2e-cas', 'device-e');
    await _op(_tab1, {
      'op': 'write',
      'path': '/memory/cas.md',
      'text': 'compare and swap',
    });
    final flushed = await _op(_tab1, {'op': 'flush'});
    final revision = flushed['storageRevision'];
    expect(revision, greaterThan(0));

    final stale = await _op(_tab1, {'op': 'casStaleSave'});
    expect(
      stale['concurrency'],
      isTrue,
      reason: 'the drive_store.js transaction must reject a stale revision',
    );
    expect(
      (await _op(_tab1, {'op': 'state'}))['storageRevision'],
      revision,
      reason: 'the stale save wrote nothing',
    );

    final retry = await _op(_tab1, {'op': 'casRetrySave'});
    expect(retry['concurrency'], isNot(isTrue));
    expect(
      retry['storageRevision'],
      revision + 1,
      reason: 'typed recovery: the correct retry CASes through',
    );
  });
}

// ── bundle build ──

/// Compiles the fixture entry (dart2js) and assembles the served bundle:
/// the compiled JS + the production IndexedDB helpers + the fixture page.
/// Skipped when the output is newer than every input (CI checkouts are
/// always fresh and compile).
///
/// The staleness check keys off the enumerated [inputs] list — a SUBSET of
/// the compiled closure (the entry imports the whole SDK barrel, so the
/// bundle transitively depends on hundreds of unlisted files). A
/// non-enumerated SDK edit will NOT trigger a local rebuild: force one
/// with `FAH_DRIVE_E2E_FORCE_BUILD=1`.
Future<void> _buildBundle() async {
  final repoRoot = Directory.current.resolveSymbolicLinksSync();
  final fixtureSrc = '$repoRoot/test/browser_ext/fixture/drive_web';
  final outDir = Directory('$repoRoot/$bundleDir');
  await outDir.create(recursive: true);
  final outJs = File('${outDir.path}/main.dart.js');

  final inputs = [
    '$fixtureSrc/main.dart',
    '$fixtureSrc/index.html',
    '$repoRoot/flutter_app/web/fs_store.js',
    '$repoRoot/flutter_app/web/drive_store.js',
    '$repoRoot/flutter_app/web/fah_cpu_worker.js',
    '$repoRoot/flutter_app/lib/sandbox/persistent_web_env.dart',
    '$repoRoot/flutter_app/lib/sandbox/fs_persistence_web.dart',
    '$repoRoot/flutter_app/lib/sandbox/unload_flush_web.dart',
    '$repoRoot/flutter_app/lib/services/cloud/idb_drive_sync_store.dart',
    '$repoRoot/flutter_app/lib/services/web_cpu/cpu_codec.dart',
    '$repoRoot/flutter_app/lib/services/web_cpu/cpu_worker_web.dart',
    '$repoRoot/flutter_app/lib/services/ext/web_worker_ext_runtime_web.dart',
    '$repoRoot/lib/src/cloud/drive_sync_engine.dart',
    '$repoRoot/lib/src/cloud/hydrating_env.dart',
    '$repoRoot/lib/src/cloud/drive_sync_store.dart',
    '$repoRoot/lib/src/cloud/drive_contract.dart',
    '$repoRoot/lib/flutter_agent_harness.dart',
  ];
  var newest = DateTime.fromMillisecondsSinceEpoch(0);
  for (final path in inputs) {
    final modified = await File(path).lastModified();
    if (modified.isAfter(newest)) newest = modified;
  }
  final stale =
      !outJs.existsSync() ||
      outJs.lastModifiedSync().isBefore(newest) ||
      Platform.environment['FAH_DRIVE_E2E_FORCE_BUILD'] == '1';

  await File('$fixtureSrc/index.html').copy('${outDir.path}/index.html');
  await File(
    '$repoRoot/flutter_app/web/fs_store.js',
  ).copy('${outDir.path}/fs_store.js');
  await File(
    '$repoRoot/flutter_app/web/drive_store.js',
  ).copy('${outDir.path}/drive_store.js');
  await File(
    '$repoRoot/flutter_app/web/fah_cpu_worker.js',
  ).copy('${outDir.path}/fah_cpu_worker.js');
  if (!stale) return;

  final compile = await Process.run(
    'dart',
    [
      'compile',
      'js',
      // The entry lives in the root package's test tree but imports
      // package:fa (flutter_app): point resolution at the app's config.
      '--packages=$repoRoot/flutter_app/.dart_tool/package_config.json',
      '--enable-asserts',
      '--no-source-maps',
      '-o',
      outJs.path,
      '$fixtureSrc/main.dart',
    ],
    workingDirectory: '$repoRoot/flutter_app',
    stdoutEncoding: utf8,
    stderrEncoding: utf8,
  );
  if (compile.exitCode != 0) {
    fail(
      'dart compile js failed for the drive E2E bundle '
      '(exit ${compile.exitCode}):\n${compile.stdout}\n${compile.stderr}',
    );
  }
}

// ── tab driving ──

/// One fixture tab: a CDP session over a page target that survives the
/// reloads every spec performs.
final class _Tab {
  _Tab._(this.targetId, this.session);

  final String targetId;
  final CdpSession session;

  /// The boot epoch of the process that last registered the handler: the
  /// entry bumps a per-tab sessionStorage counter every time the bundle
  /// loads, so a reload is positively confirmed as a NEW process (a
  /// pre-navigation evaluate can still see the old globals).
  int epoch = 0;

  static Future<_Tab> open(HeadlessChrome chrome, String url) async {
    final target = await chrome.openTab(url);
    final targetId = target['targetId'] as String;
    return _Tab._(targetId, await chrome.attachToTarget(targetId));
  }

  Future<int> readEpoch() async {
    final raw = await session.evaluate(
      'String(window.sessionStorage.getItem("driveE2eEpoch") || "0")',
    );
    return int.tryParse('$raw') ?? 0;
  }
}

/// Waits for the bundle to expose the op handler (fresh page or reload).
Future<void> _waitBooted(_Tab tab) async {
  try {
    tab.epoch = await tab.readEpoch();
  } on CdpException {
    // The first evaluate can land before the Target.createTarget
    // navigation commits: the initial empty document's origin is opaque,
    // so `sessionStorage` access throws SecurityError there — the old
    // unguarded read killed the whole suite from setUpAll on cold CI
    // runners (gh-2635, run 47631106867). Tolerate it exactly like
    // _reloadTab's poll: the pollUntil below reads only
    // `typeof window.__driveE2e` (no storage access — safe on any
    // document), so a 0 epoch here is harmless.
    tab.epoch = 0;
  }
  await pollUntil(
    () => tab.session.evaluate('typeof window.__driveE2e'),
    (v) => v == 'function',
    description: 'window.__driveE2e to appear in the fixture page',
    timeout: const Duration(seconds: 30),
  );
}

/// A REAL page reload (`Page.reload`): the test polls until the fresh
/// process re-registered the handler with an advanced boot epoch. Evaluate
/// failures while the old context tears down are tolerated — that race is
/// the reload this suite exists to drive.
Future<void> _reloadTab(_Tab tab) async {
  final before = await tab.readEpoch();
  await tab.session.send('Page.enable');
  await tab.session.send('Page.reload');
  final deadline = DateTime.now().add(const Duration(seconds: 45));
  while (DateTime.now().isBefore(deadline)) {
    try {
      final epoch = await tab.readEpoch();
      final kind = await tab.session.evaluate('typeof window.__driveE2e');
      if (epoch >= before + 1 && kind == 'function') return;
    } on CdpException {
      // Mid-teardown: the old context is dying or the new one is booting.
    }
    await Future<void>.delayed(const Duration(milliseconds: 200));
  }
  fail('the fixture page never finished reloading (handler + epoch)');
}

/// One op round-trip: JSON string in (double-encoded into a JS literal),
/// JSON string out — the honest seam across the dart2js boundary.
Future<Map<String, dynamic>> _op(_Tab tab, Map<String, Object?> payload) async {
  final raw = await tab.session.evaluate(
    'window.__driveE2e(${jsonEncode(jsonEncode(payload))})',
    awaitPromise: true,
  );
  final result = jsonDecode('$raw') as Map<String, dynamic>;
  if (result['ok'] == false) {
    fail('fixture op ${payload['op']} failed: ${result['message']}');
  }
  return result;
}

List<Map> _entries(Map<String, dynamic> listed) =>
    (listed['entries'] as List).cast<Map>();

Map<String, dynamic> _row(Map<String, dynamic> state, String path) {
  final files = state['files'] as Map<String, dynamic>;
  final entry = files[path];
  if (entry == null) fail('no drive row for $path in: ${state['files']}');
  return entry;
}
