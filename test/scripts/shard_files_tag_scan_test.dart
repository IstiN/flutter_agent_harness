// Copyright (c) 2026, the Flutter Agent Harness authors. Use of this source
// code is governed by a MIT license that can be found in the LICENSE file.

/// gh-2848 rework (PR #2850 CI red, run 52480114133, PTY/CLI integration
/// shard 0/3): `scripts/shard_files.py --tags integration` bin-packed
/// `test/ci_2773_hostile_shard_manifest_test.dart` into the integration
/// shard even though the file carries NO real `@Tags(['integration'])`
/// annotation — the only match sits inside a `'''…'''` string literal
/// (the temp-package fixture builder whose sample `b_test.dart` content
/// IS an integration-tagged file). The file contributes zero tests under
/// the leg's `--tags integration` selector, and when the #2331
/// loopback-ws loader drop victimized it, the bounded rerun ran zero
/// matching tests (`dart test` exits 79 — "No tests match") and the
/// wrapper stayed red: a phantom-tagged file both wastes a loader spawn
/// per integration shard and is UNRECOVERABLE through the retry path.
///
/// The pinned contract for `file_has_tag` (the matcher shard_files.py,
/// assert_shard_manifest.py and check_llm_tag_boundary.py all share):
/// a tag exists only as CODE — comment mentions (#963) and string
/// literals (this incident) are never tags. The green-side contrast
/// proves the string-strip does not over-strip: a real annotation
/// outside the manifest still bin-packs.
library;

import 'dart:io';

import 'package:test/test.dart';

const _shardFilesPy = 'scripts/shard_files.py';

const _realTaggedFile = '''
@Tags(['integration'])
import 'package:test/test.dart';

void main() {
  test('real tag', () {});
}
''';

/// The ci_2773 shape: the only `@Tags` lives inside a triple-quoted
/// fixture string.
const _phantomStringFile = '''
import 'dart:io';
import 'package:test/test.dart';

void main() {
  test('builds a fixture package', () {
    File('b_test.dart').writeAsStringSync(\'\'\'
@Tags(['integration'])
import 'package:test/test.dart';

void main() {}
\'\'\');
  });
}
''';

/// The #963 shape: a doc comment merely mentions the tag.
const _phantomDocFile = '''
/// Boundary probe quoting @Tags(['integration']) in prose only.
import 'package:test/test.dart';

void main() {}
''';

Future<Set<String>> _selection(Directory pkg) async {
  final proc = await Process.run(
    'python3',
    [
      File(_shardFilesPy).absolute.path,
      'shards.json',
      '0',
      '--tags',
      'integration',
    ],
    workingDirectory: pkg.path,
  );
  expect(proc.exitCode, 0, reason: proc.stderr as String);
  return (proc.stdout as String)
      .split('\n')
      .map((l) => l.trim())
      .where((l) => l.isNotEmpty)
      .toSet();
}

void main() {
  test(
    'a @Tags-shaped string literal is not a tag: the integration shard '
    'never bin-packs a phantom-tagged file (gh-2848 rework)',
    () async {
      final pkg = await Directory.systemTemp.createTemp('shard-tag-scan-');
      addTearDown(() => pkg.deleteSync(recursive: true));
      Directory('${pkg.path}/test').createSync();
      void file(String name, String body) =>
          File('${pkg.path}/test/$name').writeAsStringSync(body);

      // The manifest unit anchors the file-level flow (the incident went
      // through the runtime bin-pack of uncovered files, so the manifest
      // names a different file).
      file('manifest_unit_test.dart', _realTaggedFile);
      file('real_uncovered_test.dart', _realTaggedFile);
      file('phantom_string_test.dart', _phantomStringFile);
      file('phantom_doc_test.dart', _phantomDocFile);
      File('${pkg.path}/shards.json').writeAsStringSync(
        '{"shards": [["test/manifest_unit_test.dart"]]}',
      );

      final selection = await _selection(pkg);

      expect(
        selection,
        contains('test/manifest_unit_test.dart'),
        reason: 'sanitizer: the manifest unit is always selected',
      );
      expect(
        selection,
        contains('test/real_uncovered_test.dart'),
        reason:
            'green-side contrast: a REAL annotation outside the manifest '
            'still bin-packs — the string-literal strip must not '
            'over-strip and drop genuinely tagged files',
      );
      expect(
        selection,
        isNot(contains('test/phantom_string_test.dart')),
        reason:
            'gh-2848 rework: the @Tags token inside a triple-quoted '
            'fixture string is not a tag — bin-packing the file wastes a '
            'loader spawn per shard and, via the #2331 rerun, turns a '
            'loader ws-drop on it into an unrecoverable shard red '
            '(run 52480114133)',
      );
      expect(
        selection,
        isNot(contains('test/phantom_doc_test.dart')),
        reason: '#963: a doc-comment mention is not a tag either',
      );
    },
  );
}
