// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// The web `ExtensionStore` (gh-2608): a READ-ONLY [ExtStore] over the
/// product build's staged extension assets — `ext/ext_manifest.json` (the
/// index) and `ext/<name>/{manifest.json,main.js,trust.json}`.
///
/// On the browser there is no `<cwd>` filesystem: the staged files are
/// same-origin static assets the build published next to the app shell,
/// read through the injected [readAsset] reader (the web build wires a
/// `fetch`-based reader; tests inject maps). Trust on web comes ONLY from
/// the product build — there is no runtime trust prompt and no runtime
/// trust write. This class implements `ExtStore` (exactly `list` + `find`)
/// and deliberately does NOT extend the filesystem [ExtensionStore]: it
/// carries no write method at all (AC8, compile-time by construction).
///
/// Load-time verification (AC5): a staged `trust.json` whose capability
/// snapshot exceeds the extension's manifest is REJECTED — the record is
/// dropped with a logged reason (an extension can never widen its own
/// grant); a missing or unreadable `trust.json` is the untrusted
/// tombstone (`trust: null`), which the host skips — drives never, boot
/// unaffected (AC6). An absent `drive` key equals `false` (the trust.dart
/// legacy rule preserved, AC5/UT-trust-2).
library;

import 'dart:convert';

import 'package:flutter_agent_harness/src/js_ext/ext_manifest.dart';
import 'package:flutter_agent_harness/src/js_ext/extension_store.dart';
import 'package:flutter_agent_harness/src/js_ext/trust.dart';

/// Reads one staged asset by its build-relative path (`ext/…`); `null`
/// when the asset is absent (404, network failure).
typedef ReadStagedExtAsset = Future<String?> Function(String path);

/// The staged-index asset path (relative to the app shell's base href).
const String kExtIndexAsset = 'ext/ext_manifest.json';

/// The outcome of staged-trust verification for one extension:
/// [VerifiedTrust.trust] is the parsed trust record (null = the untrusted
/// tombstone, AC6); [VerifiedTrust.rejected] gates the load (AC5 — a
/// snapshot beyond the manifest excludes the extension from the load
/// entirely).
typedef VerifiedTrust = ({TrustRecord? trust, bool rejected});

/// A read-only store over the product build's staged JS extensions.
final class WebExtStore implements ExtStore {
  /// Creates the store over [readAsset]; [onLog] receives the rejected
  /// trust records and stage problems (never thrown).
  WebExtStore({required this.readAsset, this.onLog});

  /// Asset reader backing every read.
  final ReadStagedExtAsset readAsset;

  /// Diagnostic sink; `null` drops log lines.
  void Function(String line)? onLog;

  @override
  Future<ExtStoreListResult> list({ExtPlatformTag? forPlatform}) async {
    final names = await _stagedNames();
    final extensions = <StoredExtension>[];
    final problems = <String, String>{};
    for (final name in names) {
      final ext = await _read(name, problems);
      if (ext == null) continue;
      if (forPlatform != null && !ext.manifest.supportsPlatform(forPlatform)) {
        continue; // platform filter — not a problem.
      }
      extensions.add(ext);
    }
    return ExtStoreListResult(extensions: extensions, problems: problems);
  }

  @override
  Future<StoredExtension?> find(String name) async {
    final problems = <String, String>{};
    final names = await _stagedNames();
    if (!names.contains(name)) return null;
    return _read(name, problems);
  }

  /// The staged extension names from `ext/ext_manifest.json`. A missing or
  /// malformed index means nothing is staged — never a crash, never a
  /// directory scan.
  Future<List<String>> _stagedNames() async {
    final text = await readAsset(kExtIndexAsset);
    if (text == null) return const [];
    Object? decoded;
    try {
      decoded = jsonDecode(text);
    } on FormatException catch (error) {
      onLog?.call(
        'fa.product: $kExtIndexAsset is not valid JSON '
        '(${error.message}) — no extensions load',
      );
      return const [];
    }
    if (decoded is! Map<String, dynamic>) {
      onLog?.call(
        'fa.product: $kExtIndexAsset must be an object — no extensions '
        'load',
      );
      return const [];
    }
    final entries = decoded['extensions'];
    if (entries is! List) {
      onLog?.call(
        'fa.product: $kExtIndexAsset carries no extensions list — none '
        'load',
      );
      return const [];
    }
    final names = <String>[];
    for (final entry in entries) {
      final name = entry is Map<String, dynamic> ? entry['name'] : null;
      if (name is! String || name.isEmpty) {
        onLog?.call('fa.product: staged index entry without a name skipped');
        continue;
      }
      names.add(name);
    }
    return names;
  }

  /// Assembles one staged extension; `null` (with [problems] filled) when
  /// the staged files are invalid or the trust record fails verification.
  Future<StoredExtension?> _read(
    String name,
    Map<String, String> problems,
  ) async {
    final dir = 'ext/$name';
    final manifestText = await readAsset('$dir/manifest.json');
    if (manifestText == null) {
      problems[name] = 'missing manifest.json (staged index is stale?)';
      onLog?.call('fa.product: staged extension "$name" has no manifest');
      return null;
    }
    Object? decoded;
    try {
      decoded = jsonDecode(manifestText);
    } on FormatException catch (error) {
      problems[name] = 'invalid manifest.json: ${error.message}';
      onLog?.call(
        'fa.product: staged extension "$name" has an invalid manifest '
        '(${error.message})',
      );
      return null;
    }
    if (decoded is! Map<String, dynamic>) {
      problems[name] = 'invalid manifest.json: must be a JSON object';
      return null;
    }
    ExtensionManifest manifest;
    try {
      manifest = ExtensionManifest.fromJson(decoded);
    } on ExtManifestException catch (error) {
      problems[name] = 'invalid manifest.json: ${error.problems.join('; ')}';
      onLog?.call(
        'fa.product: staged extension "$name" has an invalid manifest '
        '(${error.problems.join('; ')})',
      );
      return null;
    }
    final mainJs = await readAsset('$dir/main.js');
    if (mainJs == null) {
      problems[name] = 'missing main.js';
      onLog?.call('fa.product: staged extension "$name" has no main.js');
      return null;
    }
    final (:trust, :rejected) = await _verifiedTrust(name, manifest, problems);
    if (rejected) return null; // excluded, reason logged + reported
    return StoredExtension(
      name: manifest.name,
      // The product build root acts as the web shell's project scope (the
      // staged assets ARE the project's extension root).
      scope: ExtStoreScope.project,
      dir: dir,
      manifest: manifest,
      mainJs: mainJs,
      trust: trust,
    );
  }

  /// Reads and verifies the staged `trust.json`: `trust: null, rejected:
  /// false` when absent or unreadable (the untrusted tombstone — the host
  /// skips it, AC6); `trust: record, rejected: false` when verified;
  /// `trust: null, rejected: true` when the snapshot exceeds the manifest
  /// (rejected at load, AC5) — the rejected extension is excluded from the
  /// load entirely.
  Future<VerifiedTrust> _verifiedTrust(
    String name,
    ExtensionManifest manifest,
    Map<String, String> problems,
  ) async {
    final text = await readAsset('ext/$name/trust.json');
    if (text == null) {
      return (trust: null, rejected: false); // untrusted tombstone (AC6)
    }
    TrustRecord? record;
    try {
      final decoded = jsonDecode(text);
      if (decoded is Map<String, dynamic>) {
        record = TrustRecord.fromJson(decoded);
      }
    } on FormatException catch (error) {
      onLog?.call(
        'fa.product: staged extension "$name" has an unreadable trust.json '
        '(${error.message}) — treated as untrusted',
      );
      return (trust: null, rejected: false);
    }
    if (record == null) return (trust: null, rejected: false);
    // AC5: the granted snapshot must stay WITHIN the manifest's declared
    // capabilities — the builder derives byte-equal snapshots, so anything
    // beyond the manifest was hand-edited after the build and is rejected.
    final within = extCapabilitiesWithin(
      record.capabilities,
      manifest.capabilities.toJson(),
    );
    if (within) return (trust: record, rejected: false);
    problems[name] =
        'product trust rejected: the trust snapshot exceeds the manifest '
        'capabilities (hand-edited staged trust is never an implicit '
        'grant)';
    onLog?.call(
      'fa.product: staged extension "$name" rejected — trust snapshot '
      'exceeds the manifest capabilities; loading gated (drives never)',
    );
    return (trust: null, rejected: true);
  }
}
