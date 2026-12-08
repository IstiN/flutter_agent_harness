// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// gh-2605: the legacy-enrollment autostart backfill — the missing upgrade
/// migration on top of the gh-2592 service definitions. Machines that
/// enrolled before `fa network login/enroll` began installing the per-user
/// launchd agent / systemd unit never repeat either command; this
/// coordinator lets the on-demand daemon recovery (`ensureConnectorDaemonRunning`)
/// bring them to service-managed state:
///
/// * installs through [ConnectorAutoStart.installAndStart] when the
///   definition file is absent OR the recorded version differs from the
///   running binary (once per home + executable version);
/// * stamps managed success — [AutoStartInstalled] /
///   [AutoStartAlreadyRunning] only — into
///   `~/.fah/network/connector-autostart.version` (non-secret: just the
///   package version, written atomically like the neighboring daemon
///   state, mode 0600 on Unix);
/// * never stamps failure, unsupported hosts, a missing compiled `fa`, or
///   a failed stamp write, so those recoveries retry later (including
///   after reboot);
/// * treats the stamp as a throttle, never as proof: the actual definition
///   file decides; a missing/empty/corrupt stamp means "not stamped", not
///   an error;
/// * single-flights concurrent in-process recoveries into one
///   install/stamp sequence (cross-process repeats are already idempotent:
///   `installAndStart` skips unchanged definitions and reports
///   [AutoStartAlreadyRunning] for a loaded agent).
///
/// Like [ConnectorAutoStart], every effect goes through injectable seams —
/// the compiled-`fa` resolver, the version source, the definition-presence
/// check, the stamp reader/writer and the installer itself — so unit tests
/// stay pure and the temporary-home tests never touch a real service
/// manager. Exported only from `lib/io.dart` — never from the pure core
/// barrel.
library;

import 'dart:async';
import 'dart:io';

import 'connector_autostart_io.dart';

/// Installs/updates the managed connector daemon; returns the typed
/// [AutoStartResult] outcome of [ConnectorAutoStart.installAndStart].
typedef ConnectorAutostartInstaller = Future<AutoStartResult> Function();

/// Outcome of [ConnectorAutostartBackfill.ensureInstalled]. Sealed: every
/// caller switches over the four cases exhaustively. Never throws.
sealed class AutostartBackfillResult {
  /// Const for the subclasses.
  const AutostartBackfillResult();

  /// True when a service-managed definition is (still) in place after this
  /// call — the recovery may then expect the managed daemon to come up.
  bool get definitionManaged => false;
}

/// Definition present and stamped with the running version — nothing done.
final class AutostartBackfillCurrent extends AutostartBackfillResult {
  /// Const.
  const AutostartBackfillCurrent();

  @override
  bool get definitionManaged => true;

  @override
  String toString() => 'autostart up to date';
}

/// Managed success: the definition was written/verified through the
/// service manager. [stampWritten] is false when the version stamp could
/// not be persisted — the installed agent stays valid; a later recovery
/// may retry the stamp (E8).
final class AutostartBackfillInstalled extends AutostartBackfillResult {
  /// Const.
  const AutostartBackfillInstalled({required this.stampWritten});

  /// Whether the version stamp landed on disk.
  final bool stampWritten;

  @override
  bool get definitionManaged => true;

  @override
  String toString() =>
      'autostart installed (stamp ${stampWritten ? 'written' : 'pending'})';
}

/// No managed success ([ConnectorAutostartInstaller] answered
/// [AutoStartFailed], [AutoStartUnsupported] or [AutoStartUninstalled]) —
/// nothing stamped, retryable on the next recovery.
final class AutostartBackfillFailed extends AutostartBackfillResult {
  /// Const.
  const AutostartBackfillFailed(this.result);

  /// The installer's typed outcome.
  final AutoStartResult result;

  @override
  String toString() => 'autostart not installed: $result';
}

/// No compiled `fa` executable is available (`dart run` checkout) — the
/// VM path is never baked into a service definition; the existing
/// on-demand spawn keeps covering presence.
final class AutostartBackfillSkipped extends AutostartBackfillResult {
  /// Const.
  const AutostartBackfillSkipped();

  @override
  String toString() => 'autostart skipped (no compiled fa)';
}

/// The version-stamp file name under `~/.fah/network/`. Content: the
/// package version that last saw a managed install, nothing else.
const String connectorAutostartStampFileName = 'connector-autostart.version';

/// The legacy-enrollment autostart backfill coordinator — owns the
/// version decision and the stamp; [ConnectorAutoStart] keeps owning all
/// service-manager commands and definition bytes.
final class ConnectorAutostartBackfill {
  /// Builds a backfill for [homeDirectory]. The defaults resolve the
  /// compiled executable, version, definition presence, stamp and install
  /// from the real host; tests inject recording fakes instead. Pass
  /// `resolveExecutable` from the binary layer (`wakeExecutable`) and
  /// `packageVersion` from the same layer's version source (`fahPackageVersion`)
  /// — lib cannot know the compiled bundle's version itself.
  ConnectorAutostartBackfill({
    required this.homeDirectory,
    this.resolveExecutable,
    this.packageVersion,
    this._isDefinitionInstalled,
    this._readStamp,
    this._writeStamp,
    this._install,
  });

  /// Every path this coordinator writes lives under it.
  final String homeDirectory;

  /// Resolves the compiled `fa` executable the definition would bake in;
  /// null (source checkout / `dart run`) means the backfill never installs.
  final String? Function()? resolveExecutable;

  /// The running binary's package version (equality against the stamp).
  final String Function()? packageVersion;

  final bool Function()? _isDefinitionInstalled;
  final String? Function()? _readStamp;
  final FutureOr<void> Function(String version)? _writeStamp;
  final ConnectorAutostartInstaller? _install;

  /// Default seams, built on first use (field initializers cannot capture
  /// `this`; `late final` can).
  late final ConnectorAutoStart _defaultAutostart = ConnectorAutoStart(
    homeDirectory: homeDirectory,
    faExecutable: () => resolveExecutable?.call() ?? '',
  );
  late final File _defaultStampFile = stampFilePath(homeDirectory);

  bool Function() get _definitionPresent =>
      _isDefinitionInstalled ?? () => _defaultAutostart.isInstalled;
  String? Function() get _stampReader =>
      _readStamp ?? () => readStampFrom(_defaultStampFile);
  FutureOr<void> Function(String version) get _stampWriter =>
      _writeStamp ?? (v) => writeStampTo(_defaultStampFile, v);
  ConnectorAutostartInstaller get _installer =>
      _install ?? _defaultAutostart.installAndStart;

  /// The in-flight recovery, when concurrent callers must join one
  /// install/stamp sequence.
  Future<AutostartBackfillResult>? _inFlight;

  /// The version stamp for the default seams.
  static File stampFilePath(String homeDirectory) =>
      File('$homeDirectory/.fah/network/$connectorAutostartStampFileName');

  /// Reads a stamp file: the trimmed non-empty content, else null — a
  /// missing, unreadable, empty or malformed stamp means "not stamped",
  /// never an error. Never throws.
  static String? readStampFrom(File file) {
    try {
      if (!file.existsSync()) return null;
      final content = file.readAsStringSync().trim();
      return content.isEmpty ? null : content;
    } on Object {
      return null;
    }
  }

  /// Atomically writes [version] to [file]: sibling temporary file +
  /// rename, mode 0600 on Unix — the same restrictive expectations as the
  /// neighboring connector daemon state. Throws on failure; the caller
  /// decides what a failed stamp means (never a success stamp).
  static Future<void> writeStampTo(File file, String version) async {
    await file.parent.create(recursive: true);
    final tmp = File('${file.path}.$pid.tmp');
    try {
      await tmp.writeAsString('$version\n', flush: true);
      if (!Platform.isWindows) {
        await Process.run('chmod', [
          '600',
          tmp.path,
        ]).catchError((_) => ProcessResult(0, 1, '', ''));
      }
      try {
        await tmp.rename(file.path);
      } on FileSystemException {
        if (await file.exists()) await file.delete();
        await tmp.rename(file.path);
      }
    } finally {
      if (await tmp.exists()) await tmp.delete();
    }
  }

  /// Runs the backfill decision once; concurrent calls join the same
  /// sequence. Never throws.
  Future<AutostartBackfillResult> ensureInstalled() {
    final inFlight = _inFlight;
    if (inFlight != null) return inFlight;
    final task = _ensureInstalled();
    _inFlight = task;
    unawaited(
      task.whenComplete(() {
        if (identical(_inFlight, task)) _inFlight = null;
      }),
    );
    return task;
  }

  Future<AutostartBackfillResult> _ensureInstalled() async {
    try {
      return await _ensureInstalledInner();
    } on Object {
      // The backfill is best-effort: a coordinator bug or an unexpected
      // IO failure must never break presence recovery. Nothing was proven
      // installed, so nothing is stamped.
      return const AutostartBackfillFailed(
        AutoStartFailed('autostart backfill failed'),
      );
    }
  }

  Future<AutostartBackfillResult> _ensureInstalledInner() async {
    // E5: `dart run` has no spawnable binary of its own — never bake a VM
    // path into a service definition.
    final exe = resolveExecutable?.call();
    if (exe == null || exe.isEmpty) return const AutostartBackfillSkipped();
    final version = packageVersion?.call() ?? '';
    // I3: the actual definition file decides; the stamp only throttles.
    final definitionPresent = _definitionPresent();
    final stamped = _stampReader() == version && version.isNotEmpty;
    if (definitionPresent && stamped) return const AutostartBackfillCurrent();
    // I2: managed success is the only success stamp.
    return _backfillOutcome(await _installer(), version);
  }

  /// Maps the installer's typed outcome onto the backfill result, stamping
  /// only managed success ([AutoStartInstalled] /
  /// [AutoStartAlreadyRunning] / [AutoStartRestarted]) with [version].
  Future<AutostartBackfillResult> _backfillOutcome(
    AutoStartResult result,
    String version,
  ) async {
    switch (result) {
      case AutoStartInstalled() ||
          AutoStartAlreadyRunning() ||
          AutoStartRestarted():
        var stampWritten = false;
        try {
          if (version.isNotEmpty) await _stampWriter(version);
          stampWritten = true;
        } on Object {
          // E8: the installed agent stays valid; a later recovery may
          // retry the stamp.
        }
        return AutostartBackfillInstalled(stampWritten: stampWritten);
      case AutoStartFailed() ||
          AutoStartUnsupported() ||
          AutoStartUninstalled():
        return AutostartBackfillFailed(result);
    }
  }
}
