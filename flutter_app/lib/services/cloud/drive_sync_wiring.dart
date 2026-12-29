// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

library;

import 'dart:async';
import 'dart:developer' as developer;

import 'package:flutter/foundation.dart'
    show
        ChangeNotifier,
        TargetPlatform,
        debugPrint,
        defaultTargetPlatform,
        kIsWeb,
        visibleForTesting;
import 'package:flutter/widgets.dart'
    show
        BuildContext,
        InheritedWidget,
        ListenableBuilder,
        StatelessWidget,
        Widget;

import 'package:flutter_agent_harness/flutter_agent_harness.dart';

import 'package:fa/sandbox/memory_shell.dart' show rebindMemoryShellFileSystem;

import 'drive_lease_registry.dart';
import 'package:flutter_agent_harness/src/network/network_account.dart'
    show jwtClaims;

import '../../network/network_session_manager.dart';
import '../drive/drive_provider_factory.dart' show appDriveBridge;
import '../ext/extension_boot.dart' show kProductExtensions;
import 'drive_sync_controller.dart';
import 'drive_sync_store_factory.dart' show defaultDriveSyncStore;
import 'drive_native_runtime.dart';
import 'drive_web_runtime.dart';
import '../project_mount_env.dart' show AppStorageCwd;

/// The gh-2631 Files = Drive product bootstrap (leg 2/2): turns the
/// substrate (DriveSyncEngine + HydratingEnv + DriveSyncController +
/// JsrDriveSyncProvider — gh-2618) into a running sync for branded hosts.
///
/// Everything here is gated on `FaProductConfig.driveSyncEnabled`: stock Fa
/// never constructs a wrapper, a store, an engine or a controller, and never
/// makes a drive call (AC5/REG-STOCK).
///
/// Scope decision (R2, owner-mandatory whole-sandbox): the decorator mounts
/// `sandboxRoot: '/'` — sessions/, apps/, memory/ and user uploads all map
/// into the single `/drive` namespace. One-time legacy migration moves
/// pre-drive top-level sandbox entries into the mounted namespace before the
/// first capture runs.
///
/// Platform scope: THIS leg wires the web sandbox (IndexedDB store,
/// virtual `/` namespace, chrome E2E per the ticket test plan).
/// Desktop/mobile containers are real host-path trees — wiring them
/// needs a container-relative drive mapping (the engine contract's
/// `/drive/…` namespace re-rooted under the app container directory,
/// with the CLI-shared sessions root and the `/project` mount excluded),
/// which is a tracked follow-up. On those platforms the wiring stays
/// unwired and logs, the app env is never wrapped.
/// Where the sync identity comes from and what its fences key on.
/// Production: the signed-in ai-native account ([NetworkSessionManager]).
/// Tests: a fixed value.
typedef DriveSyncIdentityResolver = Future<CloudIdentity?> Function()?;

/// The platform gate: whether THIS build may wrap its sandbox and sync.
/// Production: web builds only (see the library docs). Tests: forced true.
typedef DriveSyncPlatformGate = bool Function();

/// Persistent sync metadata + pending operations. Production: IndexedDB on
/// web; the memory store is the (non-persistent) fallback and the test seam.
typedef DriveSyncStoreFactory = DriveSyncStore Function();

/// The resolved wiring: the controller the Files surfaces render from, the
/// wrapped env the app must hand to sessions/browsers, and the readiness
/// assessment of the provider (R4 seam — platform quota fields land with
/// ain #217). Null members mean the feature is off or not ready: callers
/// keep using the inner env and render no sync UI.
final class DriveSyncBinding {
  const DriveSyncBinding({
    required this.controller,
    required this.env,
    this.readiness,
  });

  final DriveSyncController controller;

  /// The whole-sandbox decorator over the app env — the object every Files
  /// surface and agent session must use instead of the inner env.
  final HydratingEnv env;

  /// R4 seam: what the resolved provider actually supports. `level == stub`
  /// means the platform has not shipped its drive contract yet (ain #217).
  final CloudProviderReadiness? readiness;
}

/// What Files surfaces consume from the ambient scope (gh-2631): the live
/// controller (null until the wiring resolves) and the mounted decorator.
/// [DriveSyncWiring] is the production implementation; tests may present a
/// bare controller.
abstract interface class DriveSyncWiringFacade {
  DriveSyncController? get controller;
  HydratingEnv get syncEnv;

  /// driveSync is active but no identity has resolved yet (gh-2657) —
  /// Files surfaces render the «Sign in to sync» affordance. Always false
  /// on the bare-controller test facade.
  bool get awaitingIdentity;
}

enum _AdoptEntryOutcome { ignored, alreadyInCloud, adopted, skipped }

final class _AdoptStats {
  final counts = <_AdoptEntryOutcome, int>{};
  final skippedPaths = <String>{};
  var visited = 0;

  int operator [](_AdoptEntryOutcome outcome) => counts[outcome] ?? 0;

  void record(_AdoptEntryOutcome outcome, String path) {
    if (outcome == _AdoptEntryOutcome.skipped) skippedPaths.add(path);
    counts[outcome] = (counts[outcome] ?? 0) + 1;
  }
}

/// Owns the gh-2631 sync stack for one app process. Constructed by boot
/// AFTER the network session manager exists; [start] resolves the JSR drive
/// registration (readiness: retried on every [kProductExtensions]
/// notification), the account identity, and — once both exist — builds the
/// store/engine/controller, migrates the legacy sandbox into the mounted
/// namespace and wires the decorator. Sign-out detaches the identity fence
/// (zero network, captures queue locally); sign-in re-fences and flushes.
final class DriveSyncWiring extends ChangeNotifier
    implements DriveSyncWiringFacade {
  DriveSyncWiring({
    required this.productConfig,
    required this.innerEnv,
    required this.syncEnv,
    this.networkSessions,
    JsrDriveBridge? driveBridge,
    DriveSyncPlatformGate? platformSupported,
    DriveSyncStoreFactory? storeFactory,
    this.registrationPoll = const Duration(milliseconds: 500),
    this.registrationTimeout = const Duration(seconds: 90),
    this.flushDebounce = const Duration(seconds: 2),
    @visibleForTesting this._identityResolver,
    @visibleForTesting this._deviceId,
  }) : _driveBridge = driveBridge ?? appDriveBridge,
       _platformSupported = platformSupported ?? _defaultPlatformGate,
       _storeFactory = storeFactory ?? _defaultStoreFactory;

  final FaProductConfig productConfig;
  final ExecutionEnv innerEnv;

  @override
  final HydratingEnv syncEnv;
  final NetworkSessionManager? networkSessions;
  final JsrDriveBridge _driveBridge;
  final DriveSyncPlatformGate _platformSupported;
  final DriveSyncStoreFactory _storeFactory;
  final DriveSyncIdentityResolver? _identityResolver;
  final String? _deviceId;
  final Duration registrationPoll;
  final Duration registrationTimeout;

  /// The flush debounce handed to the built controller. Tests shorten it
  /// to pump the capture→flush bridge without real time.
  final Duration flushDebounce;

  /// The resolved platform readiness (R4): the wire-time extension quota
  /// seeds it with real values; null before the stack exists.
  CloudProviderReadiness? get readiness => _readiness;
  CloudProviderReadiness? _readiness;

  /// The in-flight wire attempt — every trigger (start, extension
  /// notification, session listener) shares ONE attempt so the polling
  /// window cannot build N stacks (gh-2631 review PRRT_…D22n).
  Future<void>? _wireAttempt;

  /// Background Drive runtime is on unless the product opts out with
  /// `driveSync.backgroundRuntimeOff`. A worker that fails to start falls
  /// back to the inline engine.
  bool get _backgroundRuntime =>
      !productConfig.featureFlags.contains('driveSync.backgroundRuntimeOff');

  static bool _usesMemorySandbox(ExecutionEnv env) {
    ExecutionEnv current = env;
    final seen = <ExecutionEnv>{};
    while (seen.add(current)) {
      if (current is MemoryExecutionEnv) return true;
      if (current is ForwardingFs) {
        current = current.delegate;
        continue;
      }
      return false;
    }
    return false;
  }

  Future<DriveEngineApi> _buildEngine({
    required DriveSyncProvider provider,
    required DriveSyncMode mode,
  }) async {
    final memory = _usesMemorySandbox(innerEnv);
    final nativeDisk = !kIsWeb && nativeDriveRuntimeAvailable && !memory;
    final container = innerEnv.appStorageCwd;
    final store = _driveEngineStore(nativeDisk, container);
    final ExecutionEnv engineEnv = nativeDisk
        ? nativeDriveContainerEnv(innerEnv, containerRoot: container)
        : innerEnv;
    if (_backgroundRuntime) {
      final client = await _startBackgroundDriveEngine(
        provider: provider,
        mode: mode,
        nativeDisk: nativeDisk,
        container: container,
      );
      if (client != null) return client;
    }
    return DriveSyncEngine(
      provider: provider,
      store: store,
      env: engineEnv,
      mode: mode,
      autoResolve: productConfig.driveAutoResolve,
    );
  }

  DriveSyncStore _driveEngineStore(bool nativeDisk, String container) {
    if (_storeFactory != _defaultStoreFactory) return _storeFactory();
    if (nativeDisk) return nativeFileDriveSyncStore('$container/.fah-drive');
    return _storeFactory();
  }

  Future<DriveEngineApi?> _startBackgroundDriveEngine({
    required DriveSyncProvider provider,
    required DriveSyncMode mode,
    required bool nativeDisk,
    required String container,
  }) async {
    if (nativeDisk) {
      final client = await _startNativeDriveEngine(provider, mode, container);
      if (client != null) return client;
    }
    return _startWebDriveEngine(provider, mode);
  }

  Future<DriveEngineApi?> _startNativeDriveEngine(
    DriveSyncProvider provider,
    DriveSyncMode mode,
    String container,
  ) async {
    return startNativeDriveRuntime(
      containerRoot: container,
      storeDirectory: '$container/.fah-drive',
      provider: provider,
      mode: mode,
      autoResolve: productConfig.driveAutoResolve,
    );
  }

  Future<DriveEngineApi?> _startWebDriveEngine(
    DriveSyncProvider provider,
    DriveSyncMode mode,
  ) async {
    if (!kIsWeb || !webDriveRuntimeAvailable) return null;
    return startWebDriveRuntime(
      provider: provider,
      files: innerEnv,
      mode: mode,
      autoResolve: productConfig.driveAutoResolve,
    );
  }

  static bool _defaultPlatformGate() => true;

  static DriveSyncStore _defaultStoreFactory() => defaultDriveSyncStore();

  DriveSyncController? _controller;
  DriveEngineApi? _engine;
  CloudIdentity? _identity;

  /// Upload ceiling resolved from the extension quota (0 = unknown → the
  /// substrate default governs).
  int _maxUploadBytes = 0;
  Timer? _pollTimer;
  Future<void>? _startFuture;
  bool _migrated = false;
  bool _disposed = false;

  /// gh-2699: fires after the wiring's initial pull settles, so a host
  /// that listed the raw namespace BEFORE the wiring resolved (the
  /// second device's session boot) can drop its cached listing and
  /// re-list the now-wired namespace without an app restart. Fed by EVERY
  /// controller pull (focus arm, Files-visible cadence, synchronize), not
  /// just the first one (gh-2699 review PRRT_…D269).
  final StreamController<void> _remoteContentReady =
      StreamController<void>.broadcast();

  /// Broadcast signal — one event per settled pull of the wired controller.
  Stream<void> get remoteContentReady => _remoteContentReady.stream;

  /// The subscription that forwards [DriveSyncController.contentPulled] into
  /// [remoteContentReady]; re-armed with every rebuilt controller.
  StreamSubscription<void>? _contentPulledSub;

  /// The monotonic auth fence of this process. Only a REAL credential
  /// change bumps it — a session-manager notification that resolves the
  /// SAME jwt returns the cached identity untouched (a spurious notify
  /// must never advance the fence). Cross-restart it resets: the store is
  /// namespaced by tenant+subject and the substrate's refencePending
  /// re-fences the queue on sign-in.
  int _authGeneration = 0;

  /// The JWT the current identity was resolved from — a NEW token for the
  /// same subject is a re-authentication and bumps the fence.
  String? _identityJwt;

  /// The controller once wired; null before the registration + identity
  /// landed (Files surfaces render no sync UI then).
  @override
  DriveSyncController? get controller => _controller;

  /// driveSync is active for this product but no account identity has
  /// resolved yet (gh-2657): the stack was never built — Files surfaces
  /// render the «Sign in to sync» affordance instead of nothing. False
  /// once wired (the live panel covers it) and after a sign-out (the
  /// stack stays armed for queued writes; the panel's unauthenticated
  /// banner is the affordance there).
  @override
  bool get awaitingIdentity =>
      !_disposed &&
      productConfig.driveSyncEnabled &&
      _platformSupported() &&
      _controller == null &&
      _identity == null;

  /// Whether the boot env must be wrapped at all: the feature is on AND
  /// this build's sandbox is drive-wirable. Boot calls this BEFORE the
  /// stores load so the whole app rides one decorator instance.
  static HydratingEnv? wrapIfNeeded(
    FaProductConfig productConfig,
    ExecutionEnv innerEnv, {
    DriveSyncPlatformGate? platformSupported,
  }) {
    final gate = platformSupported ?? _defaultPlatformGate;
    if (!productConfig.driveSyncEnabled || !gate()) return null;
    // R2 (owner decision, mandatory): the WHOLE sandbox mounts.
    if (kIsWeb || _usesMemorySandbox(innerEnv)) {
      final hydrating = HydratingEnv(inner: innerEnv, sandboxRoot: '/');
      final rebound = rebindMemoryShellFileSystem(innerEnv, hydrating);
      debugPrint(
        '[fah][drive] wrapIfNeeded sandboxRoot=/ driveRoot=${hydrating.driveRoot} '
        'shellRebound=$rebound',
      );
      return hydrating;
    }
    final container = innerEnv.appStorageCwd;
    return HydratingEnv(
      inner: nativeDriveContainerEnv(innerEnv, containerRoot: container),
      sandboxRoot: '/',
      containerRoot: container,
      uncontainedAbsoluteIsVirtual:
          defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS,
    );
  }

  /// Idempotent start: resolves the drive registration (polling until the
  /// extension registers or the timeout gives up) and the account identity,
  /// then builds the stack. Re-armed by extension-load notifications.
  Future<void> start() {
    final running = _startFuture;
    if (running != null) return running;
    if (_disposed || !_platformSupported()) return Future<void>.value();
    kProductExtensions.addListener(_onExtensionsChanged);
    networkSessions?.addListener(_onSessionsChanged);
    // Share the SAME future with session restore. Boot deliberately starts
    // wiring off the critical path, but createOrResumeSession may await it
    // later instead of opening a stale local copy before the initial pull.
    return _startFuture = _attemptWire();
  }

  @override
  void dispose() {
    _disposed = true;
    _pollTimer?.cancel();
    _contentSub?.cancel();
    _contentSub = null;
    unawaited(_contentPulledSub?.cancel());
    _contentPulledSub = null;
    kProductExtensions.removeListener(_onExtensionsChanged);
    networkSessions?.removeListener(_onSessionsChanged);
    _controller?.dispose();
    _controller = null;
    syncEnv.unwireIdentity();
    unawaited(_remoteContentReady.close());
    super.dispose();
  }

  void _onExtensionsChanged() {
    if (_controller != null || _disposed) return;
    // Guarded arm (gh-2631 review PRRT_…D231): the attempt awaits network
    // and the store open — one throw must never escape into the zone.
    unawaited(_attemptWire().catchError((Object error) {}));
  }

  void _onSessionsChanged() {
    if (_disposed) return;
    unawaited(notifyIdentityChanged());
  }

  /// Public re-evaluation of the identity fence (the session manager
  /// listener's body; tests and future triggers call it directly).
  Future<void> notifyIdentityChanged() => _onSessionsChangedGuarded();

  /// Identity transitions (the ONLY user-facing fence driver):
  /// - no account / no fresh JWT → signed out: zero network, captures queue
  ///   under the last fence (AC4);
  /// - same account, new JWT → re-auth: the fence advances and queued
  ///   writes flush under the new generation;
  /// - different subject → account switch: the stack re-scopes (the store
  ///   is namespaced by tenant+subject) and a fresh controller starts.
  Future<void> _onSessionsChangedGuarded() async {
    try {
      final identity = await _resolveIdentity();
      if (_disposed) return;
      final current = _identity;
      if (identity == null) {
        if (current != null) _signOut();
        return;
      }
      if (current == null) {
        await _signInWhenUnwired(identity);
        return;
      }
      await _applyKnownIdentity(current, identity);
    } on Object catch (error) {
      _log('identity transition failed: $error', level: 1000);
    }
  }

  /// First sign-in while unwired: reuses the live stack the sign-out left
  /// armed when the account matches (PRRT_…D24y — rebuilding would orphan
  /// the queued writes in the signed-out store); otherwise wires fresh.
  Future<void> _signInWhenUnwired(CloudIdentity identity) async {
    final armed = syncEnv.identity;
    if (armed != null &&
        _controller != null &&
        armed.tenantId == identity.tenantId &&
        armed.subject == identity.subject) {
      _signBackIn(identity);
      return;
    }
    await _attemptWire();
  }

  /// A known identity transition: same account with a new jwt → re-auth
  /// (fence bump, queued writes flush under the new generation); a
  /// different subject → account switch (the stack re-scopes — the store
  /// is namespaced by tenant+subject — and a fresh controller starts).
  Future<void> _applyKnownIdentity(
    CloudIdentity current,
    CloudIdentity identity,
  ) async {
    final sameAccount =
        identity.tenantId == current.tenantId &&
        identity.subject == current.subject;
    if (sameAccount && identity.authGeneration != current.authGeneration) {
      _reauth(identity);
    } else if (!sameAccount) {
      await _rebuild(identity);
    }
  }

  /// Single-flight wire attempt (gh-2631 review PRRT_…D22n): start, the
  /// extension listener and the session listener share ONE in-flight
  /// future, so the concurrent triggers racing inside the registration
  /// poll build exactly one stack. Errors are swallowed-and-logged
  /// (PRRT_…D231) — the arm sites fire-and-forget.
  Future<void> _attemptWire() {
    if (_disposed) return Future<void>.value();
    final inFlight = _wireAttempt;
    if (inFlight != null) return inFlight;
    final attempt = _attemptWireBody().whenComplete(() => _wireAttempt = null);
    _wireAttempt = attempt;
    return attempt;
  }

  /// Builds the stack when both the registration and an identity exist.
  Future<void> _attemptWireBody() async {
    try {
      await _attemptWireInner();
    } on Object catch (error) {
      if (_disposed) return;
      _log('wire attempt failed: $error', level: 900);
    }
  }

  Future<void> _attemptWireInner() async {
    if (_disposed) return;
    final identity = _identity ?? await _resolveIdentity();
    if (_disposed) return;
    _identity = identity;
    if (identity == null) return; // signed out — nothing to wire yet
    final registration = await _awaitRegistration();
    if (_disposed) return;
    if (registration == null) {
      _log(
        'drive registration "${productConfig.driveConfig?.extensionId}" '
        'did not become ready — sync stays off',
        level: 900,
      );
      return;
    }
    await _buildStack(registration, identity);
  }

  /// BR1/BR2 readiness: the extension registers through the JSR drive
  /// bridge at trust time — usually AFTER boot (extensions load off the
  /// boot critical path). Poll until it lands or the budget runs out; the
  /// [kProductExtensions] notification path re-arms earlier.
  Future<JsrDriveProviderRegistration?> _awaitRegistration() async {
    final extensionId = productConfig.driveConfig?.extensionId;
    if (extensionId == null || extensionId.isEmpty) return null;
    final deadline = DateTime.now().add(registrationTimeout);
    while (!_disposed) {
      final registration = _driveBridge.resolve(extensionId);
      if (registration != null) return registration;
      if (DateTime.now().isAfter(deadline)) return null;
      await Future<void>.delayed(registrationPoll);
    }
    return null;
  }

  Future<void> _buildStack(
    JsrDriveProviderRegistration registration,
    CloudIdentity identity,
  ) async {
    final syncConfig = productConfig.driveSyncConfig!;
    final provider = JsrDriveSyncProvider(
      registration: registration,
      // BR4: deliver the CURRENT account JWT on every extension call. The
      // default bridge credentials are null, which made every production
      // drive call fail in-band as unauthenticated before any HTTP request.
      credentials: () async => networkSessions?.ensureFreshJwt(),
    );
    // R4 (gh-2631 review PRRT_…D26Y): the extension quota seeds the REAL
    // upload ceiling and the binding readiness. Best-effort: a quota-less
    // or offline extension keeps the substrate default and the provider's
    // typed upload errors remain the authority.
    var usedBytes = 0;
    var quotaBytes = -1;
    try {
      final quota = await provider.quota();
      provider.maxFileBytes = quota.limit;
      _maxUploadBytes = quota.limit;
      usedBytes = quota.used;
      quotaBytes = quota.limit;
    } on Object catch (error) {
      _log(
        'drive quota unavailable ($error) — substrate default kept',
        level: 900,
      );
    }
    // Session ownership on web: publish the drive provider for the
    // late-bound lease store (a second device then sees a live foreign
    // claim instead of writing the same session).
    DriveLeaseRegistry.provider = JsrBridgeRemoteDriveProvider(
      registration: registration,
      credentials: () async => networkSessions?.ensureFreshJwt(),
    );
    final DriveEngineApi engine = await _buildEngine(
      provider: provider,
      mode: syncConfig.mode,
    );
    _engine = engine;
    syncEnv.wire(
      engine: engine,
      scope: _scopeFor(identity),
      identity: identity,
    );
    _identityJwt = _lastResolvedJwt;
    final controller = DriveSyncController(
      engine: engine,
      scope: _scopeFor(identity),
      initialIdentity: identity,
      autoLoad: false,
      flushDebounce: flushDebounce,
      quotaReader: provider.quota,
    );
    // Publish a fully loaded controller: no initial store/quota future may
    // race a sign-out, disposal or the first Files frame.
    await controller.refresh();
    // 22n: a rebuilt stack disposes the previous controller first — a
    // leaked ChangeNotifier would keep its flush/pull timers alive.
    final previous = _controller;
    if (previous != null) previous.dispose();
    _controller = controller;
    // gh-2699: every pull of this controller (initial, focus, Files-visible
    // cadence, synchronize) announces itself to hosts caching a listing.
    unawaited(_contentPulledSub?.cancel());
    _contentPulledSub = controller.contentPulled.listen(
      (_) => _announceRemoteContent(),
    );
    // 21P: the capture→flush bridge — a captured write schedules the
    // debounced flush (scheduleFlush no-ops while signed out).
    syncEnv.onCaptured = controller.scheduleFlush;
    _readiness = _readinessOf(
      provider,
      usedBytes: usedBytes,
      quotaBytes: quotaBytes,
    );
    notifyListeners();
    if (!_migrated) {
      _migrated = true;
      // Native disk files already live in the app container. The virtual
      // `/drive` migration is for web and the mobile in-memory fallback.
      if (kIsWeb || _usesMemorySandbox(innerEnv)) {
        await _migrateLegacySandbox();
      }
    }
    // AC4: writes captured while signed out (the env stayed unwired, the
    // local bytes landed) flush right after the fence returns — the
    // reconnect is invisible to the user. Scheduled arm: a failing store
    // records on the controller, it never rejects unobserved.
    await _flushQueued(controller);
    // gh-2699: the second device's session boot lists BEFORE the wiring
    // resolves, so pull once here (awaited: the bridge calls must be
    // complete when start() returns, keeping call-counting tests
    // deterministic) and then signal hosts to refresh cached listings.
    await _initialPull(controller);
    _startPolling(controller);
    // Adopt when the mount ACTUALLY has an answer, not at wiring time: the
    // first snapshot can be empty (registration not ready), and an adopt
    // pass then silently uploads nothing — exactly the session that exists
    // only on one device. Also log from the controller's own signal, since
    // its internal timer does most of the pulls.
    _contentSub ??= controller.contentPulled.listen((_) {
      final c = controller.counters;
      debugPrint(
        '[fah][drive] settled pull: files=${c.files} local=${c.local} '
        'pending=${c.pending}',
      );
      if (_adoptedOnce) return;
      _adoptedOnce = true;
      unawaited(_adoptLocalOnly(controller));
    });
    await _adoptLocalOnly(controller);
    _log(
      'Files = Drive wired (mode: ${syncConfig.mode.name}, '
      'readiness: ${_readiness?.level.name})',
    );
  }

  /// Directories that are device-local by design, or the backing store of
  /// the mount itself — never adopted.
  static const _adoptSkipTop = {
    'drive',
    '.fah',
    '.fah-drive',
    'tmp',
    'cache',
    'caches',
    'logs',
    'lost+found',
  };

  /// Adopts files this device already has but the cloud does not.
  ///
  /// The sync captures a write as it happens; nothing ever compared the
  /// local tree with the snapshot. So everything written BEFORE the drive
  /// armed — or while the host token was dead, or before the login — stayed
  /// on one device forever: last week's session, today's chat, the whole
  /// memory store never reached the second computer. This pass closes that
  /// hole once per wiring: every local file absent from the snapshot is
  /// uploaded, then the queue flushes.
  ///
  /// Best-effort by contract: any failure is logged and the boot continues
  /// (an unreachable provider must never block the app).
  Future<void> _adoptLocalOnly(DriveSyncController controller) async {
    final engine = _engine;
    final identity = _identity ?? controller.identity;
    if (_disposed || engine == null || identity == null) return;
    try {
      final scope = _scopeFor(identity);
      final snapshot = await engine.store.load(scope.mountKey);
      debugPrint('[fah][drive] adopt: pass started (mount=${scope.mountKey})');
      final stats = await _walkLocalOnly(engine, scope, identity, snapshot);
      final adopted = stats[_AdoptEntryOutcome.adopted];
      debugPrint(
        '[fah][drive] adopt: pass done — visited=${stats.visited} '
        'adopted=$adopted '
        'alreadyInCloud=${stats[_AdoptEntryOutcome.alreadyInCloud]} '
        'skipped=${stats.skippedPaths.length}',
      );
      if (adopted > 0) {
        await engine.flush(scope, identity);
        await controller.refresh();
        debugPrint('[fah][drive] adopt: $adopted local-only file(s) uploaded');
      }
      if (stats.skippedPaths.isNotEmpty) {
        debugPrint(
          '[fah][drive] adopt: ${stats.skippedPaths.length} path(s) skipped',
        );
      }
    } on Object catch (error) {
      _log('drive adopt skipped: $error', level: 900);
    }
  }

  bool _skipLocalOnlyEntry(String dir, String? container, FileInfo entry) =>
      (dir == '/' || dir == container) && _adoptSkipTop.contains(entry.name);

  void _queueLocalOnlyDirectory(
    List<String> pending,
    _AdoptStats stats,
    FileInfo entry,
  ) {
    if (pending.length > 200) {
      stats.record(_AdoptEntryOutcome.skipped, entry.path);
    } else {
      pending.add(entry.path);
    }
  }

  Future<_AdoptStats> _walkLocalOnly(
    DriveEngineApi engine,
    DriveMountScope scope,
    CloudIdentity identity,
    DriveWorkspaceSnapshot snapshot,
  ) async {
    final stats = _AdoptStats();
    final container = syncEnv.containerRoot;
    final pending = <String>[container ?? '/'];
    while (pending.isNotEmpty && stats.visited < 4000) {
      final level = List.of(pending);
      pending.clear();
      for (final dir in level) {
        stats.visited++;
        final listed = await syncEnv.listDir(dir);
        if (!listed.isOk) continue;
        for (final entry in listed.valueOrNull ?? const <FileInfo>[]) {
          if (_skipLocalOnlyEntry(dir, container, entry)) continue;
          if (entry.kind == FileKind.directory) {
            _queueLocalOnlyDirectory(pending, stats, entry);
            continue;
          }
          final outcome = await _adoptFileEntry(
            engine,
            scope,
            identity,
            snapshot,
            entry,
          );
          stats.record(outcome, entry.path);
          if (stats.visited % 16 == 0) {
            await Future<void>.delayed(Duration.zero);
          }
        }
      }
    }
    return stats;
  }

  DrivePath? _adoptableDrivePath(FileInfo entry) {
    // The listing index is a derived sidecar: the repo rebuilds it.
    if (entry.name == '.listing-index.json') return null;
    final drivePath = _drivePathFor(entry.path);
    if (drivePath == null ||
        HydratingEnv.isServicePath(drivePath.relativePath)) {
      return null;
    }
    return drivePath;
  }

  /// True when the path is already known to the drive snapshot (possibly
  /// with a pending upload) and must not be re-adopted. A snapshot row whose
  /// size differs from the local file is a local edit whose deferred capture
  /// never reached the outbox (for example a reload inside the debounce):
  /// return false so the local copy is uploaded.
  bool _skipAdoptExisting(
    DriveWorkspaceSnapshot snapshot,
    DrivePath drivePath,
    FileInfo entry,
  ) {
    final existing = snapshot.files[drivePath.absolute];
    if (existing == null) return false;
    final pending = snapshot.pending.any(
      (op) => op.path.absolute == drivePath.absolute,
    );
    if (pending || existing.size == entry.size) return true;
    debugPrint(
      '[fah][drive] adopt: ${entry.path} local size differs '
      '(${entry.size} vs snapshot ${existing.size}) — uploading local copy',
    );
    return false;
  }

  Future<_AdoptEntryOutcome> _adoptFileEntry(
    DriveEngineApi engine,
    DriveMountScope scope,
    CloudIdentity identity,
    DriveWorkspaceSnapshot snapshot,
    FileInfo entry,
  ) async {
    final drivePath = _adoptableDrivePath(entry);
    if (drivePath == null) return _AdoptEntryOutcome.ignored;
    if (_skipAdoptExisting(snapshot, drivePath, entry)) {
      return _AdoptEntryOutcome.alreadyInCloud;
    }
    if (_maxUploadBytes > 0 && entry.size > _maxUploadBytes) {
      debugPrint(
        '[fah][drive] adopt: ${entry.path} skipped — ${entry.size} '
        'bytes over the $_maxUploadBytes cap',
      );
      return _AdoptEntryOutcome.skipped;
    }
    final bytes = await syncEnv.readBinaryFile(entry.path);
    if (!bytes.isOk) {
      debugPrint(
        '[fah][drive] adopt: ${entry.path} read failed — ${bytes.errorOrNull}',
      );
      return _AdoptEntryOutcome.ignored;
    }
    try {
      await engine.enqueueUpload(
        scope,
        identity,
        drivePath,
        bytes.valueOrNull!,
      );
    } on Object catch (error) {
      _log('drive adopt: ${entry.path} skipped ($error)', level: 900);
      return _AdoptEntryOutcome.skipped;
    }
    debugPrint('[fah][drive] adopt: ${entry.path} queued for upload');
    return _AdoptEntryOutcome.adopted;
  }

  /// The mount's own drive path for a sandbox path (`/sessions/a.jsonl` →
  /// `/drive/sessions/a.jsonl`); null when the env cannot map it.
  DrivePath? _drivePathFor(String sandboxPath) {
    try {
      return DrivePath.parse(syncEnv.mapPath(sandboxPath));
    } on Object {
      return null;
    }
  }

  final Completer<void> _settled = Completer<void>();

  /// Completes when the mount has its FIRST answer (a snapshot exists — even
  /// an empty one). This is the event boot should wait for: a timeout is a
  /// guess, and the incognito boot guessed 0.3s too early every time.
  Future<void> get settled => _settled.future;

  /// How often an open app re-checks the cloud. The owner wrote in one
  /// window, switched to another and «ничего не появилось»: the mount only
  /// pulled at boot, so a second device never caught up while it stayed
  /// open. One listing round-trip every few seconds keeps them together.
  static const Duration pollInterval = Duration(seconds: 12);

  bool _polling = false;

  /// The adopt pass runs once the mount has a real answer.
  bool _adoptedOnce = false;
  StreamSubscription<void>? _contentSub;

  /// Starts the background pull loop (idempotent, cancelled on dispose).
  void _startPolling(DriveSyncController controller) {
    _pollTimer?.cancel();
    if (_disposed) return;
    _pollTimer = Timer.periodic(pollInterval, (_) {
      if (_disposed || _polling) return;
      _polling = true;
      unawaited(_pollOnce(controller).whenComplete(() => _polling = false));
    });
  }

  Future<void> _pollOnce(DriveSyncController controller) async {
    final watch = Stopwatch()..start();
    try {
      await controller.synchronizeBackground();
      _logPull('periodic', controller, watch);
    } on Object catch (error) {
      _log('periodic drive pull failed: $error', level: 90);
    }
  }

  /// One compact line per pull: what the mount knows after it. The owner
  /// asked for real logging — without this a «nothing appeared» report left
  /// no trace at all of whether the pull ran, what it saw or what it skipped.
  void _logPull(String kind, DriveSyncController controller, Stopwatch watch) {
    if (!_settled.isCompleted && controller.hasAnswer) _settled.complete();
    final c = controller.counters;
    debugPrint(
      '[fah][drive] pull ($kind): ${watch.elapsedMilliseconds}ms '
      'files=${c.files} local=${c.local} pending=${c.pending} '
      'state=${controller.overallState.runtimeType}'
      '${controller.lastError == null ? '' : ' lastError=${controller.lastError}'}',
    );
  }

  /// gh-2699: best-effort first pull right after wiring. Never throws — a
  /// transient failure is logged and the controller records `lastError`;
  /// [remoteContentReady] still fires (through the controller's
  /// [DriveSyncController.contentPulled] bridge) so the host re-lists.
  Future<void> _initialPull(DriveSyncController controller) async {
    if (_disposed) return;
    final watch = Stopwatch()..start();
    try {
      await controller.pull();
      _logPull('initial', controller, watch);
    } on Object catch (error) {
      _log('initial drive pull failed: $error', level: 90);
    }
  }

  /// gh-2699: forwards a settled pull to [remoteContentReady] — the host
  /// drops its cached listing and re-reads the wired namespace.
  void _announceRemoteContent() {
    if (_disposed || _remoteContentReady.isClosed) return;
    _remoteContentReady.add(null);
  }

  Future<void> _flushQueued(DriveSyncController controller) async {
    final identity = controller.identity;
    if (identity == null) return;
    try {
      final scope = _scopeFor(identity);
      await _engine?.refencePending(scope, identity);
      await _engine?.flush(scope, identity, respectRetryAt: true);
      await controller.refresh();
      _log(
        'drive flush done: state=${controller.overallState} '
        'lastError=${controller.lastError}',
      );
    } on Object catch (error) {
      _log('queued-write flush failed: $error', level: 900);
    }
  }

  /// Sign-out (AC4): the controller pauses ALL network (badges localOnly,
  /// flush/pull no-op) while the decorator stays wired under the LAST
  /// fence — writes made while signed out are captured into the queue
  /// locally (zero network) and flush after sign-in. Unwiring the
  /// decorator here would make it a passthrough and signed-out writes
  /// would never sync (gh-2631 review PRRT_…D24y).
  void _signOut() {
    _controller?.signOut();
    _identity = null;
    _identityJwt = null;
    _log('drive sync signed out — capture stays armed, network paused');
  }

  /// Sign back in on the SAME account (the decorator stayed armed under
  /// the last fence — PRRT_…D24y): reuse the live stack, advance the
  /// fence, and let the controller's signIn re-fence + flush the
  /// signed-out queue (its signIn runs refencePending + flush).
  void _signBackIn(CloudIdentity identity) {
    _identity = identity;
    _identityJwt = _lastResolvedJwt;
    syncEnv.wire(
      engine: _engine!,
      scope: _scopeFor(identity),
      identity: identity,
    );
    _controller!.signIn(identity);
    _log(
      'drive sync signed back in — queue re-fenced under '
      'auth generation ${identity.authGeneration}',
    );
  }

  /// Same account re-authenticated: advance the fence, re-fence the queue,
  /// flush. The controller's signIn already runs refencePending + flush.
  void _reauth(CloudIdentity identity) {
    final controller = _controller;
    if (controller == null) return;
    _identity = identity;
    _identityJwt = _lastResolvedJwt;
    controller.signIn(identity);
    syncEnv.wire(
      engine: _engine!,
      scope: _scopeFor(identity),
      identity: identity,
    );
    _log(
      'drive sync re-fenced onto auth generation ${identity.authGeneration}',
    );
  }

  /// Account switch: the mount scope (and its store namespace) follows the
  /// identity, so the whole controller re-scopes. The previous account's
  /// queue stays under its own mount key and re-activates when that account
  /// signs in again.
  Future<void> _rebuild(CloudIdentity identity) async {
    _controller?.dispose();
    _controller = null;
    _identity = identity;
    _authGeneration = 0;
    await _attemptWire();
  }

  DriveMountScope _scopeFor(CloudIdentity identity) =>
      DriveMountScope.forIdentity(
        providerId: _providerId(),
        connectionId: _effectiveDeviceId,
        identity: identity,
      );

  String _providerId() => _engine?.provider.providerId ?? 'jsr-drive';

  String get _effectiveDeviceId =>
      _deviceId ??
      networkSessions?.wallet.identityPub ??
      'fa-device-${productConfig.productId}';

  CloudProviderReadiness _readinessOf(
    JsrDriveSyncProvider provider, {
    required int usedBytes,
    required int quotaBytes,
  }) {
    final capabilities = provider.capabilities;
    return CloudProviderReadiness(
      capabilities: capabilities,
      // The AIN platform plan state rides the extension contract (ain #217);
      // until it ships, the plan is assumed active for signed-in users and
      // the provider's typed errors remain the authority. used/quota bytes
      // are the wire-time extension quota (PRRT_…D26Y) — real values when
      // the extension answers, the substrate defaults otherwise.
      planEnabled: true,
      featureAllowed: true,
      usedBytes: usedBytes,
      quotaBytes: quotaBytes,
    );
  }

  // ── identity resolution ──

  String? _lastResolvedJwt;

  /// The drive identity of the signed-in account: tenant = the product's
  /// auth deployment, subject = the JWT `sub` claim (immutable issuer
  /// subject — NEVER the email), device = the wallet identity key. The SAME
  /// jwt resolves to the cached identity (no fence bump); a NEW jwt for the
  /// same subject re-authenticates (bump); a new subject switches accounts.
  Future<CloudIdentity?> _resolveIdentity() async {
    final injected = _identityResolver;
    if (injected != null) return injected();
    final sessions = networkSessions;
    if (sessions == null || !sessions.hasAccount) return null;
    final jwt = await sessions.ensureFreshJwt();
    if (jwt == null || jwt.isEmpty) return null;
    final cached = _identity;
    if (cached != null && jwt == _identityJwt) return cached;
    final identity = resolveDriveIdentity(
      jwt: jwt,
      tenantId: _tenantId,
      deviceId: _effectiveDeviceId,
      nextGeneration: () => ++_authGeneration,
    );
    if (identity == null) {
      _log('JWT carries no usable sub claim — drive sync stays signed out');
      return null;
    }
    _lastResolvedJwt = jwt;
    return identity;
  }

  /// The tenant is the auth deployment the product binds to (stable per
  /// product profile; the store namespaces by tenant+subject).
  String get _tenantId =>
      productConfig.authEndpoint?.host ??
      networkSessions?.baseUrl.host ??
      'ai-native';

  // ── one-time legacy migration ──

  /// Moves pre-drive top-level sandbox entries into the mounted namespace
  /// (`/<name>` → `/drive/<name>`) so an upgrading device finds its files.
  /// Runs against the INNER env (no capture) and best-effort: a failed
  /// entry is logged and left in place.
  @visibleForTesting
  Future<void> migrateLegacySandboxForTest() => _migrateLegacySandbox();

  /// Test seam for the private identity resolution (the CRAP gate's
  /// coverage arms: no sessions, no account, empty/unusable jwt, the
  /// cached-jwt fast path).
  @visibleForTesting
  Future<CloudIdentity?> resolveIdentityForTest() => _resolveIdentity();

  Future<void> _migrateLegacySandbox() async {
    try {
      final root = await innerEnv.listDir('/');
      if (!root.isOk) return;
      for (final entry in root.valueOrNull!) {
        if (entry.name == 'drive') continue;
        final source = entry.path.startsWith('/')
            ? entry.path
            : '/${entry.path}';
        final target = '/drive/${entry.name}';
        final targetExists = await innerEnv.exists(target);
        if (targetExists.isOk && targetExists.valueOrNull == true) {
          continue;
        }
        final moved = await _moveRecursively(source, target);
        _log(
          moved
              ? 'legacy sandbox moved: $source → $target'
              : 'legacy sandbox move failed: $source (left in place)',
          level: moved ? 800 : 900,
        );
      }
    } on Object catch (error) {
      _log('legacy sandbox migration skipped: $error', level: 900);
    }
  }

  Future<bool> _moveRecursively(String source, String target) async {
    // Fast path: the env can rename atomically (memory/web envs can).
    final renamable = switch (innerEnv) {
      final RenamableFileSystem r => r,
      _ => null,
    };
    if (renamable != null) {
      final renamed = await renamable.renamePath(source, target);
      if (renamed.isOk) return true;
    }
    return _copyThenRemove(source, target);
  }

  Future<bool> _copyThenRemove(String source, String target) async {
    try {
      final info = await innerEnv.fileInfo(source);
      if (!info.isOk) return false;
      if (info.valueOrNull!.kind == FileKind.directory) {
        (await innerEnv.createDir(target, recursive: true)).getOrThrow();
        final children = await innerEnv.listDir(source);
        if (!children.isOk) return false;
        for (final child in children.valueOrNull!) {
          final childSource = child.path.startsWith('/')
              ? child.path
              : '$source/${child.name}';
          if (!await _copyThenRemove(childSource, '$target/${child.name}')) {
            return false;
          }
        }
        (await innerEnv.remove(
          source,
          recursive: true,
          force: true,
        )).getOrThrow();
        return true;
      }
      final bytes = await innerEnv.readBinaryFile(source);
      if (!bytes.isOk) return false;
      (await innerEnv.createDir(
        _parentOf(target),
        recursive: true,
      )).getOrThrow();
      (await innerEnv.writeBinaryFile(target, bytes.valueOrNull!)).getOrThrow();
      (await innerEnv.remove(source, force: true)).getOrThrow();
      return true;
    } on Object {
      return false;
    }
  }

  String _parentOf(String path) {
    final slash = path.lastIndexOf('/');
    return slash <= 0 ? '/' : path.substring(0, slash);
  }

  void _log(String message, {int level = 800}) {
    developer.log(message, name: 'fa.drive.sync', level: level);
  }

  /// Pure identity resolution off a live JWT (gh-2631 R1): the subject is
  /// the issuer `sub` claim, treated as an opaque string (gh-2657 R1:
  /// email-shaped subs are valid — the platform drive API keys tenancy on
  /// that raw subject), never a display name; the tenant is the product's
  /// auth deployment. Null when the token carries no usable subject
  /// (opaque bearer tokens, empty or control-character subjects keep the
  /// drive signed out).
  @visibleForTesting
  static CloudIdentity? resolveDriveIdentity({
    required String jwt,
    required String tenantId,
    required String deviceId,
    required int Function() nextGeneration,
  }) {
    final claims = jwtClaims(jwt);
    final subject = claims?['sub'];
    if (subject is! String ||
        subject.isEmpty ||
        RegExp(r'[\x00-\x1f\x7f]').hasMatch(subject)) {
      return null;
    }
    return CloudIdentity(
      tenantId: tenantId,
      subject: subject,
      deviceId: deviceId,
      authGeneration: nextGeneration(),
    );
  }
}

/// The ambient Files = Drive scope: surfaces read the wiring (and through
/// it the live controller) via [DriveSyncScope.maybeOf]. Stock Fa (and any
/// product without a wired sync) resolves null — every consumer renders the
/// byte-identical stock surface (AC5). The inherited rebuild follows the
/// wiring's structural changes (controller appears on sign-in, disappears
/// on sign-out).
final class DriveSyncScope extends StatelessWidget {
  const DriveSyncScope({
    super.key,
    this.wiring,
    this.controller,
    required this.child,
  }) : assert(
         wiring == null || controller == null,
         'wiring and a bare controller are mutually exclusive',
       );

  /// The production wiring (null on stock Fa / widget-test harnesses).
  final DriveSyncWiring? wiring;

  /// A bare controller for surfaces/tests that bypass the bootstrap.
  final DriveSyncController? controller;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final sync = wiring;
    if (sync != null) {
      return ListenableBuilder(
        listenable: sync,
        builder: (context, _) => _DriveSyncInherited(sync, child: child),
      );
    }
    final bare = controller;
    if (bare == null) return child;
    return ListenableBuilder(
      listenable: bare,
      builder: (context, _) =>
          _DriveSyncInherited(_BareWiring(bare), child: child),
    );
  }

  /// Null for stock Fa and before the wiring resolves its controller —
  /// callers keep the stock rendering either way.
  static DriveSyncWiringFacade? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_DriveSyncInherited>()?.wiring;

  /// Maps an env path onto its drive-contract path under the mounted
  /// sandbox root (`/` → `/x` maps to `/drive/x`; `/sessions` →
  /// `/sessions/x` maps to `/drive/x`). Relative paths resolve through the
  /// live env cwd, so a session at `/chats/A` badges `note.md` as
  /// `/drive/chats/A/note.md`; already-absolute legacy `/chats/A/...` paths
  /// stay unchanged. Null outside the mount or when the path violates the
  /// drive path rules (sensitive names stay local-only, no badge).
  static DrivePath? drivePathOf(BuildContext context, String envPath) {
    final sync = maybeOf(context);
    if (sync == null) return null;
    final env = sync.syncEnv;
    final root = env.sandboxRoot;
    final cwd = env.cwd;
    final resolved = envPath.startsWith('/') || cwd.isEmpty
        ? envPath
        : cwd.endsWith('/')
        ? '$cwd$envPath'
        : '$cwd/$envPath';
    final String relative;
    if (root == '/') {
      relative = resolved.startsWith('/') ? resolved : '/$resolved';
    } else if (resolved == root) {
      relative = '';
    } else if (resolved.startsWith('$root/')) {
      relative = resolved.substring(root.length);
    } else {
      return null;
    }
    try {
      return relative.isEmpty || relative == '/'
          ? DrivePath.parse('/drive')
          : DrivePath.parse('/drive$relative');
    } on FormatException {
      return null;
    }
  }
}

final class _DriveSyncInherited extends InheritedWidget {
  const _DriveSyncInherited(this.wiring, {required super.child});

  final DriveSyncWiringFacade? wiring;

  @override
  bool updateShouldNotify(_DriveSyncInherited oldWidget) =>
      wiring != oldWidget.wiring;
}

/// A bare-controller facade (test/surface harness path).
final class _BareWiring implements DriveSyncWiringFacade {
  _BareWiring(this.controller);

  @override
  final DriveSyncController controller;

  @override
  bool get awaitingIdentity => false;

  @override
  HydratingEnv get syncEnv =>
      HydratingEnv(inner: MemoryExecutionEnv(), sandboxRoot: '/');
}
