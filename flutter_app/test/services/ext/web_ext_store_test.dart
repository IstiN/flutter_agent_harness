// gh-2608: the web ExtensionStore — a READ-ONLY ExtStore over the staged
// product assets (`ext/ext_manifest.json` + `ext/<name>/…`), read through
// an injected asset reader (the web build fetches same-origin files; no
// `<cwd>` filesystem exists on the browser).
//
// AC8 is compile-time by construction: `WebExtStore` implements `ExtStore`
// (exactly `list` + `find`) and does NOT extend `ExtensionStore`, so it
// carries no `write`, no `setTrust`, no `remove` — a reference to any of
// those members against this type fails to compile, which is the "no write
// path" guarantee. These tests pin the structural half of that promise.
library;

import 'dart:convert';

import 'package:fa/services/ext/web_ext_store.dart';
import 'package:flutter_agent_harness/src/js_ext/ext_manifest.dart';
import 'package:flutter_agent_harness/src/js_ext/extension_store.dart';
import 'package:flutter_agent_harness/src/js_ext/trust.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const manifestJson = {
    'name': 'ain-drive',
    'version': '1.0.0',
    'platforms': ['web'],
    'capabilities': {'drive': true, 'network': true},
  };
  const manifestCaps = {
    'network': true,
    'allowedCommands': <String>[],
    'keys': false,
    'fs': false,
    'tools': false,
    'menus': false,
    'drive': true,
    'hooks': <String>[],
  };
  const mainJs = '// drive extension\n';

  Map<String, String> stagedFixture({
    Map<String, dynamic>? trustCaps,
    bool omitTrust = false,
    Map<String, dynamic>? manifest,
  }) {
    final trust = jsonEncode({
      'source': 'product',
      'sourceRef': 'host-product',
      'contentSha256': 'deadbeef',
      'capabilities': trustCaps ?? manifestCaps,
      'grantedAt': '2026-12-03T00:00:00.000Z',
    });
    return {
      'ext/ext_manifest.json': jsonEncode({
        'schemaVersion': 1,
        'extensions': [
          {'name': 'ain-drive', 'version': '1.0.0'},
        ],
      }),
      'ext/ain-drive/manifest.json': jsonEncode(manifest ?? manifestJson),
      'ext/ain-drive/main.js': mainJs,
      if (!omitTrust) 'ext/ain-drive/trust.json': trust,
    };
  }

  WebExtStore store(Map<String, String> files, {List<String>? logs}) {
    final onLog = logs == null ? null : (String line) => logs.add(line);
    return WebExtStore(readAsset: (path) async => files[path], onLog: onLog);
  }

  test('UT-store-1: implements the read-only ExtStore contract only', () {
    final webStore = store(stagedFixture());
    // The reader interface — and nothing beyond it. WebExtStore does not
    // extend ExtensionStore, so no write/setTrust/remove exists to call.
    expect(webStore, isA<ExtStore>());
    expect(webStore, isNot(isA<ExtensionStore>()));
  });

  test(
    'lists the staged extension with its manifest, source, and trust',
    () async {
      final result = await store(
        stagedFixture(),
      ).list(forPlatform: ExtPlatformTag.web);
      expect(result.problems, isEmpty);
      expect(result.extensions, hasLength(1));
      final ext = result.extensions.single;
      expect(ext.name, 'ain-drive');
      expect(ext.manifest.name, 'ain-drive');
      expect(ext.mainJs, mainJs);
      expect(ext.trust, isNotNull);
      expect(ext.trust!.source, ExtTrustSource.product);
      expect(ext.trust!.sourceRef, 'host-product');
      expect(ext.dir, 'ext/ain-drive');
    },
  );

  test(
    'platform filtering drops staged extensions for other platforms',
    () async {
      final result = await store(
        stagedFixture(),
      ).list(forPlatform: ExtPlatformTag.cli);
      expect(result.extensions, isEmpty);
      expect(result.problems, isEmpty);
    },
  );

  test('a missing index stages nothing (no directory scanning)', () async {
    final result = await store(const {}).list(forPlatform: ExtPlatformTag.web);
    expect(result.extensions, isEmpty);
    expect(result.problems, isEmpty);
  });

  test(
    'a missing trust.json is an untrusted tombstone, not a problem',
    () async {
      final result = await store(
        stagedFixture(omitTrust: true),
      ).list(forPlatform: ExtPlatformTag.web);
      expect(result.extensions, hasLength(1));
      expect(result.extensions.single.trust, isNull);
      expect(result.problems, isEmpty);
    },
  );

  test('a trust snapshot exceeding the manifest is rejected at load with a '
      'logged reason (AC5)', () async {
    final logs = <String>[];
    final elevated = <String, dynamic>{...manifestCaps, 'keys': true};
    final rejected = await store(
      stagedFixture(trustCaps: elevated),
      logs: logs,
    ).list(forPlatform: ExtPlatformTag.web);
    expect(rejected.extensions, isEmpty);
    expect(
      rejected.problems['ain-drive'],
      contains('trust snapshot exceeds the manifest'),
    );
    expect(logs.join('\n'), contains('ain-drive'));
    // `find` refuses the elevated record too.
    final found = await store(
      stagedFixture(trustCaps: elevated),
    ).find('ain-drive');
    expect(found, isNull);
  });

  test(
    'an equal snapshot passes; equality is what the build derives (AC5)',
    () async {
      final result = await store(
        stagedFixture(trustCaps: manifestCaps),
      ).list(forPlatform: ExtPlatformTag.web);
      expect(result.extensions, hasLength(1));
    },
  );

  test(
    'a malformed staged manifest is a reported problem, never a crash',
    () async {
      final files = stagedFixture()
        ..['ext/ain-drive/manifest.json'] = '{"name": broken';
      final result = await store(files).list(forPlatform: ExtPlatformTag.web);
      expect(result.extensions, isEmpty);
      expect(result.problems['ain-drive'], contains('manifest.json'));
    },
  );

  test('a missing main.js is a reported problem', () async {
    final files = stagedFixture()..remove('ext/ain-drive/main.js');
    final result = await store(files).list(forPlatform: ExtPlatformTag.web);
    expect(result.extensions, isEmpty);
    expect(result.problems['ain-drive'], contains('main.js'));
  });

  test('find returns the staged extension; unknown names are null', () async {
    final webStore = store(stagedFixture());
    final found = await webStore.find('ain-drive');
    expect(found, isNotNull);
    expect(found!.manifest.name, 'ain-drive');
    expect(await webStore.find('nope'), isNull);
  });

  // CRAP-ratchet coverage (app-crap-gate): _stagedNames' defensive
  // branches were the only uncovered lines of the gate's worst offender
  // (comp 9 @ 64.7% cov = CRAP 12.56 > 12.0). These pin each malformed
  // index shape as a logged, empty result — never a crash, never a scan.
  test('a malformed index JSON logs and stages nothing', () async {
    final logs = <String>[];
    final files = stagedFixture()..['ext/ext_manifest.json'] = '{ broken';
    final result = await store(
      files,
      logs: logs,
    ).list(forPlatform: ExtPlatformTag.web);
    expect(result.extensions, isEmpty);
    expect(result.problems, isEmpty);
    expect(
      logs.join('\n'),
      contains('ext/ext_manifest.json is not valid JSON'),
    );
  });

  test('a non-object index (array) logs and stages nothing', () async {
    final logs = <String>[];
    final files = stagedFixture()
      ..['ext/ext_manifest.json'] = jsonEncode(['not-an-object']);
    final result = await store(
      files,
      logs: logs,
    ).list(forPlatform: ExtPlatformTag.web);
    expect(result.extensions, isEmpty);
    expect(result.problems, isEmpty);
    expect(logs.join('\n'), contains('must be an object'));
  });

  test('an index without an extensions list logs and stages nothing', () async {
    final logs = <String>[];
    final files = stagedFixture()
      ..['ext/ext_manifest.json'] = jsonEncode({'schemaVersion': 1});
    final result = await store(
      files,
      logs: logs,
    ).list(forPlatform: ExtPlatformTag.web);
    expect(result.extensions, isEmpty);
    expect(result.problems, isEmpty);
    expect(logs.join('\n'), contains('carries no extensions list'));
  });

  test('index entries without a usable name are skipped with a log', () async {
    final logs = <String>[];
    final files = <String, String>{
      'ext/ext_manifest.json': jsonEncode({
        'schemaVersion': 1,
        'extensions': [
          'a-bare-string',
          {'version': '1.0.0'},
          {'name': ''},
          42,
          {'name': 'ain-drive', 'version': '1.0.0'},
        ],
      }),
      'ext/ain-drive/manifest.json': jsonEncode(manifestJson),
      'ext/ain-drive/main.js': mainJs,
      'ext/ain-drive/trust.json': jsonEncode({
        'source': 'product',
        'sourceRef': 'host-product',
        'contentSha256': 'beef',
        'capabilities': manifestCaps,
        'grantedAt': '2026-12-03T00:00:00.000Z',
      }),
    };
    final result = await store(
      files,
      logs: logs,
    ).list(forPlatform: ExtPlatformTag.web);
    expect(result.extensions.map((ext) => ext.name), ['ain-drive']);
    expect(result.problems, isEmpty);
    expect(logs.join('\n'), contains('without a name skipped'));
  });

  test('multiple staged extensions load in index order (2+ items)', () async {
    final guardManifest = const {
      'name': 'crap-guard',
      'version': '0.1.0',
      'capabilities': <String, dynamic>{'tools': true},
    };
    final files = <String, String>{
      'ext/ext_manifest.json': jsonEncode({
        'schemaVersion': 1,
        'extensions': [
          {'name': 'ain-drive', 'version': '1.0.0'},
          {'name': 'crap-guard', 'version': '0.1.0'},
        ],
      }),
      'ext/ain-drive/manifest.json': jsonEncode(manifestJson),
      'ext/ain-drive/main.js': mainJs,
      'ext/ain-drive/trust.json': jsonEncode({
        'source': 'product',
        'sourceRef': 'host-product',
        'contentSha256': 'beef',
        'capabilities': manifestCaps,
        'grantedAt': '2026-12-03T00:00:00.000Z',
      }),
      'ext/crap-guard/manifest.json': jsonEncode(guardManifest),
      'ext/crap-guard/main.js': '// guard\n',
      'ext/crap-guard/trust.json': jsonEncode({
        'source': 'product',
        'sourceRef': 'host-product',
        'contentSha256': 'beef',
        'capabilities': const {
          'network': false,
          'allowedCommands': <String>[],
          'keys': false,
          'fs': false,
          'tools': true,
          'menus': false,
          'drive': false,
          'hooks': <String>[],
        },
        'grantedAt': '2026-12-03T00:00:00.000Z',
      }),
    };
    final result = await store(files).list(forPlatform: ExtPlatformTag.web);
    expect(result.extensions.map((ext) => ext.name), [
      'ain-drive',
      'crap-guard',
    ]);
    expect(result.problems, isEmpty);
  });
}
