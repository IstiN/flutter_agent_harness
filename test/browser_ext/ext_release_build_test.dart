// gh-2794 IT-1/2 — the REAL packaging build (scripts/build_browser_ext.sh)
// over temporary git fixtures, asserting the version stamping end to end:
// the zip and the unpacked directory derive from ONE staged manifest, so
// a release tag lands in both (AC1/AC2), a git-derived development
// version lands in both (AC3), the existing CWS transformations survive
// (AC6: comment + dev-key stripping, single root MV3 manifest, guard
// passes), and every fail-loud rule fires BEFORE packaging (AC4).
//
// Fixture design (offline, seconds): a mini repo carrying the REAL
// scripts (build_browser_ext.sh + fetch_vendor_assets.sh +
// ext_package_guard.py + ext_release_version.py), a fixture manifest
// (commented, dev key, version 0.3.0 — the exact placeholder this card
// kills), real icons, and a tiny file:// vendor lock — the same
// no-network trick cws_compliance_test.dart's E1 uses for the fetcher.
// dart2js compiles a trivial embedded agent (dart is required by the
// build script's first branch on machines that have it — the fixture
// exercises that branch honestly).
//
// Tagged `integration`: spawns real processes and git; the default gate
// stays fast. CI runs it in the browser-ext.yml extension suite (which
// rebuilds on every build-script change) and the per-PR integration
// shards.
@Tags(['integration'])
@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:test/test.dart';

const fixtureTag = 'v1.0.78';

void main() {
  final repoRoot = _repoRoot();
  final workspaces = <String, Directory>{};

  setUpAll(() {
    workspaces['tagged'] = _fixtureRepo(repoRoot, tags: [fixtureTag]);
    workspaces['notags'] = _fixtureRepo(repoRoot, tags: const []);
    workspaces['dirty'] = _fixtureRepo(repoRoot, tags: [fixtureTag]);
  });

  tearDownAll(() {
    for (final dir in workspaces.values) {
      try {
        dir.deleteSync(recursive: true);
      } on FileSystemException {
        // Best effort — never fail a run on cleanup.
      }
    }
  });

  /// Build in [fixture] with [args]; returns the process result.
  ProcessResult build(Directory fixture, List<String> args) => Process.runSync(
    'bash',
    ['scripts/build_browser_ext.sh', ...args],
    workingDirectory: fixture.path,
  );

  /// The packaged root manifest, read from the zip with package:archive
  /// (strict bytes — the same entry Chrome's loader would parse).
  Map<String, dynamic> zipManifest(Directory fixture) {
    final zip = File('${fixture.path}/build/fa-extension.zip');
    expect(zip.existsSync(), isTrue, reason: 'build must produce the zip');
    final archive = ZipDecoder().decodeBytes(zip.readAsBytesSync());
    final entry = archive.findFile('manifest.json');
    expect(entry, isNotNull, reason: 'zip must carry the root manifest');
    final text = utf8.decode(entry!.content as List<int>);
    // The packaged manifest must be STRICT JSON (no // comments) — the
    // CWS uploader rejects comments even though Chrome is lenient.
    return jsonDecode(text) as Map<String, dynamic>;
  }

  Map<String, dynamic> unpackedManifest(Directory fixture) =>
      jsonDecode(
            File(
              '${fixture.path}/build/fa-extension/manifest.json',
            ).readAsStringSync(),
          )
          as Map<String, dynamic>;

  String stagedManifestText(Directory fixture) =>
      File('${fixture.path}/build/pack/manifest.json').readAsStringSync();

  void expectE5Consistency(Directory fixture) {
    // E5/AC2: zip manifest, staged manifest and unpacked manifest are
    // byte-identical — one artifact truth, no skew.
    final zipBytes = _zipEntryBytes(fixture, 'manifest.json');
    final stagedBytes = File(
      '${fixture.path}/build/pack/manifest.json',
    ).readAsBytesSync();
    final unpackedBytes = File(
      '${fixture.path}/build/fa-extension/manifest.json',
    ).readAsBytesSync();
    expect(zipBytes, stagedBytes, reason: 'zip entry == staged manifest');
    expect(zipBytes, unpackedBytes, reason: 'zip entry == unpacked manifest');
  }

  void expectNoDevKeyAndStrict(
    Directory fixture,
    Map<String, dynamic> manifest,
  ) {
    expect(
      manifest.containsKey('key'),
      isFalse,
      reason: 'the dev key must stay stripped from packaged artifacts',
    );
    expect(manifest['manifest_version'], 3);
    expect(
      stagedManifestText(fixture),
      isNot(contains('//')),
      reason: 'the staged manifest must be comment-stripped strict JSON',
    );
  }

  group('IT-1: release path (AC1/AC2/AC6)', () {
    test(
      'build --release-version v1.0.78 stamps 1.0.78 into zip + unpacked',
      () {
        final fixture = workspaces['tagged']!;
        final res = build(fixture, ['--release-version', fixtureTag]);
        expect(res.exitCode, 0, reason: '${res.stdout}${res.stderr}');

        final zipM = zipManifest(fixture);
        expect(zipM['version'], '1.0.78', reason: 'AC1: numeric release tag');
        expect(zipM['version_name'], fixtureTag, reason: 'diagnostic identity');
        expectNoDevKeyAndStrict(fixture, zipM);
        expectE5Consistency(fixture);

        final unpacked = unpackedManifest(fixture);
        expect(unpacked['version'], '1.0.78', reason: 'AC2: same identity');
        expect(unpacked['version_name'], fixtureTag);
      },
    );

    test('the built zip passes the CWS shape guard (AC6)', () {
      final fixture = workspaces['tagged']!;
      final res = Process.runSync('python3', [
        'scripts/ext_package_guard.py',
        'check',
        'build/fa-extension.zip',
      ], workingDirectory: fixture.path);
      expect(res.exitCode, 0, reason: '${res.stdout}${res.stderr}');
    });

    test('AC4: overflowing release input fails before packaging', () {
      final fixture = workspaces['tagged']!;
      final before = _zipBytesOrNull(fixture);
      final res = build(fixture, ['--release-version', 'v1.0.78.5.6']);
      expect(res.exitCode, isNot(0), reason: 'five components exceed Chrome');
      expect(
        '${res.stderr}',
        contains('1.0.78.5.6'),
        reason: 'the failure names the offending value',
      );
      expect(
        _zipBytesOrNull(fixture),
        before,
        reason: 'no new zip is packaged from an invalid release input',
      );
    });

    test('AC4: dirty tree + release input fails loud (supply-chain rule)', () {
      final fixture = workspaces['dirty']!;
      final res = Process.runSync('bash', [
        '-c',
        'printf "// dirty\\n" >> browser_ext/sw/main.js '
            '&& bash scripts/build_browser_ext.sh '
            '--release-version $fixtureTag',
      ], workingDirectory: fixture.path);
      expect(res.exitCode, isNot(0), reason: 'a release must be clean');
      final out = '${res.stdout}${res.stderr}';
      expect(out.toLowerCase(), contains('dirty'));
      // E6: the failure names the STATE, never the file names or diffs.
      expect(out, isNot(contains('main.js')));
    });
  });

  group('IT-2: development path (AC3/E1/E2/E3)', () {
    test('E2: exact tag describes to no spurious fourth component', () {
      final fixture = workspaces['tagged']!;
      final res = build(fixture, const []);
      expect(res.exitCode, 0, reason: '${res.stdout}${res.stderr}');
      final zipM = zipManifest(fixture);
      expect(zipM['version'], '1.0.78');
      expect(zipM['version_name'], fixtureTag);
      expectE5Consistency(fixture);
    });

    test('AC3: a commit past the tag maps to tag.n in both artifacts', () {
      final fixture = workspaces['tagged']!;
      _commitTrackedChange(fixture, 'sw/main.js', '// second commit\n');
      final res = build(fixture, const []);
      expect(res.exitCode, 0, reason: '${res.stdout}${res.stderr}');

      final describe = _git(fixture, ['describe', '--tags', '--long']);
      expect(describe, startsWith('$fixtureTag-1-g'));
      final zipM = zipManifest(fixture);
      expect(zipM['version'], '1.0.78.1', reason: 'AC3 mapping');
      expect(zipM['version_name'], describe, reason: 'full describe kept');
      expectE5Consistency(fixture);
    });

    test('E3: rebuilding the same source is byte-identical; a later commit '
        'cannot reproduce the version', () {
      final fixture = workspaces['tagged']!;
      final first = stagedManifestText(fixture);
      final res = build(fixture, const []);
      expect(res.exitCode, 0, reason: '${res.stdout}${res.stderr}');
      expect(
        stagedManifestText(fixture),
        first,
        reason: 'deterministic rebuild',
      );

      _commitTrackedChange(fixture, 'sw/main.js', '// third commit\n');
      build(fixture, const []);
      final next = zipManifest(fixture);
      expect(next['version'], '1.0.78.2');
      expect(next['version'], isNot('1.0.78.1'));
    });

    test(
      'dev build on a dirty tree keeps the numeric identity, marks dirty',
      () {
        final fixture = workspaces['dirty']!;
        _commitTrackedChange(fixture, 'sw/main.js', '// second commit\n');
        final res = Process.runSync('bash', [
          '-c',
          'printf "// dirty dev\\n" >> browser_ext/sw/main.js '
              '&& bash scripts/build_browser_ext.sh',
        ], workingDirectory: fixture.path);
        expect(res.exitCode, 0, reason: '${res.stdout}${res.stderr}');
        final zipM = zipManifest(fixture);
        expect(zipM['version'], '1.0.78.1');
        expect(zipM['version_name'].toString(), contains('dirty'));
      },
    );

    test('E1: a shallow checkout with no tags ships the declared fallback, '
        'not 0.3.0', () {
      final fixture = workspaces['notags']!;
      final res = build(fixture, const []);
      expect(res.exitCode, 0, reason: '${res.stdout}${res.stderr}');
      final zipM = zipManifest(fixture);
      expect(zipM['version'], '0.0.0', reason: 'declared dev fallback');
      final versionName = zipM['version_name'].toString();
      expect(versionName, contains('0.0.0-dev'));
      expect(
        '${res.stdout}${res.stderr}',
        isNot(contains('0.3.0')),
        reason: 'the placeholder never leaks into an artifact',
      );
      expectE5Consistency(fixture);
    });

    test('E1: a release input on a tagless checkout fails before any '
        'artifact is written', () {
      final fixture = workspaces['notags']!;
      // The dev-path E1 test above built successfully in this fixture;
      // clear its artifacts so "nothing was written" is testable.
      final buildDir = Directory('${fixture.path}/build');
      if (buildDir.existsSync()) buildDir.deleteSync(recursive: true);
      final res = build(fixture, ['--release-version', fixtureTag]);
      expect(res.exitCode, isNot(0), reason: '${res.stdout}${res.stderr}');
      expect(
        res.stderr,
        contains('cannot prove its tree state'),
        reason: 'no describable source — the release claim is unprovable',
      );
      expect(
        File('${fixture.path}/build/fa-extension.zip').existsSync(),
        isFalse,
        reason: 'the failure must happen before packaging',
      );
    });

    test('E1: an empty --release-version value fails loud instead of '
        'silently degrading to the dev path', () {
      // RED prediction: the wrapper's ${release_version:+...} expansion
      // drops an empty-but-set value, so a release leg runs the dev
      // path and exits 0 (gh-2794 rework thread 1, gap 2).
      final fixture = workspaces['tagged']!;
      final res = build(fixture, ['--release-version', '']);
      expect(res.exitCode, isNot(0), reason: '${res.stdout}${res.stderr}');
      expect(
        res.stderr,
        contains('empty release version input'),
        reason: 'the resolver must see and reject the empty value',
      );
    });
  });

  group('E6: packaged metadata hygiene', () {
    test('manifest version metadata carries tags/counts/sha/dirty only', () {
      for (final fixture in workspaces.values) {
        final zip = File('${fixture.path}/build/fa-extension.zip');
        if (!zip.existsSync()) continue;
        for (final name in ['manifest.json']) {
          final bytes = _zipEntryBytes(fixture, name);
          final text = utf8.decode(bytes);
          for (final banned in [
            'BEGIN ',
            'password',
            'api_key',
            '/home/',
            '/Users/',
          ]) {
            expect(
              text.contains(banned),
              isFalse,
              reason: '$fixture: $name carries "$banned"',
            );
          }
        }
      }
    });
  });
}

/// Create the mini fixture repo: real scripts + fixture extension tree
/// + tiny file:// vendor lock + git history (optionally tagged).
Directory _fixtureRepo(String repoRoot, {required List<String> tags}) {
  final fixture = Directory.systemTemp.createTempSync('fa-ext-rel-');
  final ext = Directory('${fixture.path}/browser_ext')
    ..createSync(recursive: true);
  final scripts = Directory('${fixture.path}/scripts')
    ..createSync(recursive: true);

  // The REAL scripts under test — copied verbatim, never re-implemented.
  for (final name in [
    'build_browser_ext.sh',
    'fetch_vendor_assets.sh',
    'ext_package_guard.py',
    'ext_release_version.py',
  ]) {
    File('$repoRoot/scripts/$name').copySync('${scripts.path}/$name');
  }

  // The fixture manifest: the REAL source manifest (dev key, placeholder
  // version) plus a // comment — exactly the CWS-hostile surface the
  // build must strip while stamping the resolved version.
  final realManifest = File('$repoRoot/browser_ext/manifest.json');
  File('${ext.path}/manifest.json').writeAsStringSync(
    '// gh-2794 fixture: comments must be stripped, key dropped, '
    'version stamped\n${realManifest.readAsStringSync()}',
  );

  // Runtime tree (names mirror the real layout the zip script expects).
  File('${ext.path}/sw/main.js')
    ..parent.createSync(recursive: true)
    ..writeAsStringSync('// fixture service worker\n');
  File('${ext.path}/content/content.js')
    ..parent.createSync(recursive: true)
    ..writeAsStringSync('// fixture content script\n');
  File('${ext.path}/panel/panel.html')
    ..parent.createSync(recursive: true)
    ..writeAsStringSync('<html>panel</html>\n');
  File('${ext.path}/offscreen.html').writeAsStringSync('<html>off</html>\n');
  final icons = Directory('${ext.path}/icons')..createSync(recursive: true);
  for (final icon in Directory(
    '$repoRoot/browser_ext/icons',
  ).listSync().whereType<File>().where((f) => f.path.endsWith('.png'))) {
    icon.copySync('${icons.path}/${icon.uri.pathSegments.last}');
  }

  // Trivial embedded agent — the build script's dart2js branch runs on
  // any machine with a Dart SDK (CI), so the fixture carries a real
  // package for it to compile.
  final dartDir = Directory('${ext.path}/dart')..createSync(recursive: true);
  File('${dartDir.path}/pubspec.yaml').writeAsStringSync(
    'name: fixture_agent\npublish_to: none\nenvironment:\n'
    '  sdk: ^3.0.0\n',
  );
  File('${dartDir.path}/agent_main.dart').writeAsStringSync('void main() {}\n');

  // Tiny offline vendor lock: one file:// asset, sha-pinned — the same
  // no-network fixture trick cws_compliance_test.dart E1 uses.
  final vendorAsset = File('${fixture.path}/vendor-src/fixture-engine.js')
    ..parent.createSync(recursive: true)
    ..writeAsStringSync('// vendored fixture engine\n');
  File('${ext.path}/vendor.lock.json').writeAsStringSync(
    jsonEncode({
      'engines': {
        'fixture': {
          'version': '0.0.0',
          'files': [
            {
              'name': 'fixture-engine.js',
              'url': vendorAsset.uri.toString(),
              'sha256': _sha256(vendorAsset),
            },
          ],
        },
      },
    }),
  );

  // Git history: one initial commit, optionally the release tag on it.
  _git(fixture, ['init', '-q']);
  _git(fixture, ['config', 'user.email', 'fixture@example.invalid']);
  _git(fixture, ['config', 'user.name', 'fixture']);
  _git(fixture, ['add', '-A']);
  _git(fixture, ['commit', '-q', '-m', 'fixture base']);
  for (final tag in tags) {
    _git(fixture, ['tag', tag]);
  }
  return fixture;
}

void _commitTrackedChange(Directory fixture, String relPath, String content) {
  final f = File('${fixture.path}/browser_ext/$relPath');
  f.writeAsStringSync(f.readAsStringSync() + content);
  _git(fixture, ['commit', '-q', '-a', '-m', 'fixture: change']);
}

String _git(Directory fixture, List<String> args) {
  final res = Process.runSync('git', args, workingDirectory: fixture.path);
  expect(
    res.exitCode,
    0,
    reason: 'git ${args.join(' ')} failed: ${res.stderr}',
  );
  return (res.stdout as String).trim();
}

List<int>? _zipBytesOrNull(Directory fixture) {
  final zip = File('${fixture.path}/build/fa-extension.zip');
  if (!zip.existsSync()) return null;
  return zip.readAsBytesSync();
}

List<int> _zipEntryBytes(Directory fixture, String name) {
  final zip = File('${fixture.path}/build/fa-extension.zip');
  final archive = ZipDecoder().decodeBytes(zip.readAsBytesSync());
  final entry = archive.findFile(name);
  expect(entry, isNotNull, reason: 'zip entry $name missing');
  return entry!.content as List<int>;
}

String _sha256(File file) {
  // dart:io has no sha256; the fetcher validates against THIS value, so
  // compute it with the same tooling the lock contract uses (python3).
  final res = Process.runSync('python3', [
    '-c',
    'import sys,hashlib;'
        'sys.stdout.write(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())',
    file.path,
  ]);
  return (res.stdout as String).trim();
}

/// The repo root (dart test runs with the package root as CWD).
String _repoRoot() {
  var dir = Directory.current.resolveSymbolicLinksSync();
  for (var i = 0; i < 6; i++) {
    if (File('$dir/pubspec.yaml').existsSync() &&
        Directory('$dir/scripts').existsSync()) {
      return dir;
    }
    dir = '$dir/..';
  }
  throw StateError('repo root not found above ${Directory.current.path}');
}
