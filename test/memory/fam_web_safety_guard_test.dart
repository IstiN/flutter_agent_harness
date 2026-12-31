// gh-2878 follow-through: flutter_agent_memory 0.4.0's MAIN barrel became
// web-hostile — `src/search.dart` now exports `memory_embedding_index.dart`
// (sqlite3 → dart:ffi) and `memory_hybrid_search.dart` (imports the index),
// and dart2js fails the whole web graph with "Dart library 'dart:ffi' is
// not available on this platform" (40 build_product_web_test failures).
// `dart:io` imports survive the web compile (0.3.1 exported
// `command_registry.dart`/`input_loader.dart` and stayed green); only the
// ffi taint is fatal.
//
// The harness fix follows the house conditional-idiom (lib/io.dart,
// sqlite3_engine_stub.dart): `lib/src/memory/fam_api.dart` conditionally
// routes the package surface — the full main barrel on the VM
// (`fam_io.dart`), a ffi-free re-export on the web (`fam_web.dart`, the
// exact 0.3.1-era surface plus the web-safe embedding *provider*
// contract). The harness never references the embedding index/hybrid
// surface (grep lib/ — zero uses), so the web variant loses nothing.
//
// RED prediction (recorded before the fix): the direct-import scan fails
// on the 10 `lib/src/memory/**` files still importing the package main
// barrel directly.
import 'dart:io';

import 'package:test/test.dart';

const libDir = 'lib';
const barrel = 'package:flutter_agent_memory/flutter_agent_memory.dart';
const ffiTainted = [
  'memory_embedding_index.dart',
  'memory_hybrid_search.dart',
];

void main() {
  /// Comment-stripped text (whole-line and trailing `// …`) so doc
  /// explanations that NAME the tainted files don't trip the contains
  /// scans — same normalization the quickjs vendor pin test uses.
  String code(String path) {
    final raw = File(path).readAsStringSync();
    return raw.split('\n').map((l) {
      final comment = l.indexOf('//');
      return comment >= 0 ? l.substring(0, comment) : l;
    }).join('\n');
  }

  group('fam web-safety guard (flutter_agent_memory via fam_api)', () {
    test('AC1: no lib/ file imports the package main barrel directly', () {
      final offenders = <String>[];
      Directory(libDir)
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.endsWith('.dart'))
          .forEach((f) {
        final text = code(f.path);
        if (text.contains("import '$barrel'")) offenders.add(f.path);
      });
      expect(
        offenders,
        isEmpty,
        reason:
            'these files must import the conditional barrel fam_api.dart '
            'instead — the package main barrel is ffi-tainted since 0.4.0 '
            '(memory_embedding_index → sqlite3) and kills every dart2js '
            'compile of the harness graph. (fam_io.dart EXPORTS the barrel '
            'on purpose — it is the VM variant; only imports are banned.)',
      );
    });

    test('AC2: fam_api routes the web variant when dart:io is absent', () {
      final api = File('$libDir/src/memory/fam_api.dart').readAsStringSync();
      expect(
        api,
        contains("if (dart.library.io)"),
        reason:
            'fam_api.dart must use the house conditional-export idiom — '
            'the VM gets the full barrel, the web gets the ffi-free one',
      );
    });

    test('AC3: the web variant never exports the ffi-tainted surface', () {
      final web = code('$libDir/src/memory/fam_web.dart');
      for (final tainted in ffiTainted) {
        expect(
          web,
          isNot(contains(tainted)),
          reason:
              'fam_web.dart must not export $tainted — it pulls '
              'package:sqlite3 → dart:ffi into every web compile',
        );
      }
      expect(
        web,
        isNot(contains("src/search.dart'")),
        reason:
            'exporting the package search.dart wholesale would drag the '
            'ffi-tainted exports back in — the web variant enumerates the '
            'pure search files individually',
      );
    });
  });
}
