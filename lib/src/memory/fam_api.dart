/// Conditional flutter_agent_memory surface for the harness memory
/// subsystem.
///
/// Import THIS file (never the package barrel directly — pinned by
/// `test/memory/fam_web_safety_guard_test.dart`):
///
/// - VM (`dart.library.io` present): `fam_io.dart` = the package's full
///   main barrel, including the 0.4.0 embeddings/hybrid surface.
/// - Web: `fam_web.dart` = the same surface minus the ffi-tainted
///   embedding index/hybrid exports (sqlite3 → dart:ffi kills every
///   dart2js compile of the harness graph — the 40
///   `test/scripts/build_product_web_test.dart` failures before gh-2878's
///   fix).
///
/// Same idiom as `lib/io.dart` and the sqlite3 engine stub.
library;

export 'fam_web.dart' if (dart.library.io) 'fam_io.dart';
