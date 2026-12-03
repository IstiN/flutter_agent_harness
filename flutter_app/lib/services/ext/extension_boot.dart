// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// The web boot wiring for product JS extensions (gh-2608): owns the
/// process-wide [AppExtensionService] over the read-only staged-asset
/// store, loads it for branded web products, and unloads it on teardown.
///
/// Boot contract (AC3): the load runs AFTER routes mount, off the boot
/// critical path — a product without staged extensions boots exactly as
/// today (no blocking; the only touch is one background asset GET of the
/// staged index, which 404s when nothing is staged; the store never
/// writes). Extension failures are typed and non-fatal: a throwing store
/// or engine is logged under `fa.product` and the app boots identically.
///
/// Trust contract: trust on web comes ONLY from the product build — the
/// web store is read-only and there is no runtime trust prompt (v1).
library;

import 'dart:async';
import 'dart:developer' as developer;

import 'package:flutter/foundation.dart' show ChangeNotifier, kIsWeb;
import 'package:flutter_agent_harness/flutter_agent_harness.dart'
    show ExecutionEnv, FaProductConfig;
import 'package:flutter_agent_harness/src/js_ext/extension_host.dart'
    show ExtLoadReport;
import 'package:flutter_agent_harness/src/js_ext/extension_store.dart'
    show ExtStore, StoredExtension;
import 'package:flutter_agent_harness/src/js_ext/ext_manifest.dart'
    show ExtPlatformTag;
import 'package:flutter_agent_harness/src/js_ext/jsr_runtime.dart'
    show JsrRuntime;
import 'package:flutter_agent_harness/src/drive/jsr_drive_bridge.dart'
    show JsrDriveBridge;

import 'app_extension_service.dart';
import 'ext_asset_reader.dart' show readStagedExtAsset;
import 'extension_boot_lifecycle.dart';
import 'web_ext_store.dart';

/// The process-wide extension runtime (one app, one service). Tests build
/// fresh holders; production goes through [kProductExtensions] and
/// [bootProductExtensions].
final ProductExtensionRuntime kProductExtensions = ProductExtensionRuntime();

/// Boots the product's staged JS extensions over [env] (gh-2608). No-op
/// (null) off web and for stock Fa — non-web shells and stock boots are
/// untouched (AC10/REG-boot-1). Fire-and-forget from the boot pipeline;
/// failures never propagate.
Future<ExtLoadReport?> bootProductExtensions({
  required ExecutionEnv env,
  required FaProductConfig productConfig,
}) {
  return kProductExtensions.load(env: env, productConfig: productConfig);
}

/// Owns the app's extension lifecycle: boot-time load, the loaded surface,
/// and teardown (AC9). A [ChangeNotifier] — notified when a boot load
/// attempt completes (success or failure) so listeners (the app shell) can
/// react to the load landing (gh-2608 E3: the drive slot's re-resolve
/// trigger).
final class ProductExtensionRuntime extends ChangeNotifier {
  AppExtensionService? _service;
  ExtLoadReport? _lastReport;
  Object? _lastError;
  bool _unloadHookAttached = false;

  /// Whether the service is instantiated (loaded or loading).
  bool get isLoaded => _service != null;

  /// The last successful load report; null before a load or after unload.
  ExtLoadReport? get lastReport => _lastReport;

  /// The typed failure of the last load (null on success).
  Object? get lastError => _lastError;

  /// The loaded service; null before a successful load (or after unload).
  AppExtensionService? get service => _service;

  /// Loads the staged extensions. Returns the host's load report, or null
  /// when the platform/product has no extension path (non-web, stock Fa)
  /// or the load failed (typed, logged — non-fatal).
  ///
  /// All collaborators are injectable for tests: [store] (default: the
  /// read-only [WebExtStore] over the staged assets), [runtimeFactory]
  /// (default: the per-build engine factory) and [driveBridge] (default:
  /// [appDriveBridge], the bridge the drive factory resolves from).
  Future<ExtLoadReport?> load({
    required ExecutionEnv env,
    required FaProductConfig productConfig,
    bool web = kIsWeb,
    ExtStore? store,
    JsrRuntime Function(StoredExtension ext)? runtimeFactory,
    JsrDriveBridge? driveBridge,
    void Function(String line)? onLog,
  }) async {
    if (!web || productConfig.isStock) return null;
    if (_service != null) return _lastReport; // idempotent boot
    void sink(String line) {
      if (onLog != null) {
        onLog(line);
        return;
      }
      developer.log(line, name: 'fa.product');
    }

    try {
      final service = AppExtensionService(
        env: env,
        store: store ?? WebExtStore(readAsset: readStagedExtAsset, onLog: sink),
        runtimeFactory: runtimeFactory,
        driveBridge: driveBridge,
      );
      final report = await service.load(platform: ExtPlatformTag.web);
      _service = service;
      _lastReport = report;
      _lastError = null;
      _attachUnloadHook();
      // The load outcome is logged (IT-boot-3): skip reasons (untrusted,
      // platform, invalid) and errors surface under fa.product; a clean
      // load stays quiet except the loaded names.
      final skips = report.skipped;
      if (skips.isNotEmpty) {
        for (final entry in skips.entries) {
          sink('extension "${entry.key}" skipped: ${entry.value}');
        }
      }
      if (report.errors.isNotEmpty) {
        for (final entry in report.errors.entries) {
          sink('extension "${entry.key}" failed: ${entry.value}');
        }
      }
      sink(
        'extensions loaded: ${report.loaded.isEmpty ? "none" : report.loaded.join(", ")}',
      );
      // The load landed — release the E3 waiters (the shell rebuilds and
      // re-resolves the drive slot; a real load is what un-hides it).
      notifyListeners();
      return report;
    } catch (error, stack) {
      // Typed, non-fatal (AC3 invariant): the app boots identically when
      // extensions fail — the drive slot just stays hidden with the
      // factory's usual reason.
      _lastError = error;
      sink('extension load failed (non-fatal): $error\n$stack');
      // Failed loads notify too: the re-attempt re-hides the slot (the
      // provider stays unregistered) instead of leaving a stale wait.
      notifyListeners();
      return null;
    }
  }

  /// Teardown (AC9): `host.unloadAll()` unregisters every drive provider
  /// and disposes every engine — a post-teardown drive factory resolution
  /// returns null with the BR1/BR2 reason. Idempotent.
  Future<void> unload() async {
    final service = _service;
    _service = null;
    _lastReport = null;
    if (service == null) return;
    await service.host.unloadAll();
  }

  /// Best-effort teardown on page shutdown (web): a full page reload
  /// replays registrations from scratch anyway (E5); this hook gives the
  /// unload a definite call site.
  void _attachUnloadHook() {
    if (_unloadHookAttached) return;
    _unloadHookAttached = true;
    attachExtensionUnloadHook(unload);
  }
}
