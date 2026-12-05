import 'dart:developer' as developer;

import '../cloud/drive_sync_mode.dart';

/// The product.json `drive:` block (gh-2573, v4): a JSR-extension provider
/// reference. The harness never learns any endpoint, URL or payload
/// contract — those live INSIDE the host's drive-provider extension. The
/// block carries only `{ provider: "jsr", extensionId, cacheBudgetBytes }`;
/// the factory resolves [extensionId] through the JSR drive bridge at boot
/// and hides the whole drive slot (with a logged reason) when the
/// extension is unknown, untrusted or unavailable.
///
/// Parsing follows the gh-2567 profile conventions: malformed entries are
/// DROPPED with a warning (the drive feature stays hidden), never a
/// crashed boot.
final class FaDriveConfig {
  const FaDriveConfig._(this.extensionId, this.cacheBudgetBytes);

  /// The only provider delivery mechanism the harness ships (v4):
  /// JSR extensions via the `jsr.ext.drives` bridge.
  static const jsrProvider = 'jsr';

  /// Default local content-cache budget (the ticket's ≈200 MiB profile
  /// default). LRU eviction lives in the engine, not the store.
  static const defaultCacheBudgetBytes = 200 * 1024 * 1024;

  /// The id of the JSR extension that provides the drive
  /// (`jsr.ext.drives.registerProvider` id). The extension owns its
  /// provider-specific endpoint configuration — nothing of it leaks into
  /// product.json.
  final String extensionId;

  /// Local content-cache budget in bytes (LRU under this ceiling).
  final int cacheBudgetBytes;

  /// Parse-or-drop: returns null when the block is absent or malformed
  /// (warning emitted via [onWarning], or logged under `fa.product`).
  static FaDriveConfig? fromJson(
    Object? node, {
    void Function(String message)? onWarning,
  }) {
    void warn(String message) {
      if (onWarning != null) {
        onWarning(message);
      } else {
        developer.log(message, name: 'fa.product', level: 900);
      }
    }

    if (node == null) return null;
    if (node is! Map) {
      warn('product drive must be a map — ignoring the drive feature');
      return null;
    }
    final provider = node['provider'];
    if (provider != jsrProvider) {
      warn(
        'product drive.provider must be "$jsrProvider" '
        '(got: $provider) — ignoring the drive feature',
      );
      return null;
    }
    final extensionId = node['extensionId'];
    if (extensionId is! String ||
        extensionId.isEmpty ||
        RegExp(r'[\x00-\x1f\x7f\s]').hasMatch(extensionId)) {
      warn(
        'product drive.extensionId must be a non-empty plain id — '
        'ignoring the drive feature',
      );
      return null;
    }
    final budgetRaw = node['cacheBudgetBytes'];
    var budget = defaultCacheBudgetBytes;
    if (budgetRaw != null) {
      if (budgetRaw is! int || budgetRaw <= 0) {
        warn(
          'product drive.cacheBudgetBytes must be a positive integer — '
          'the default ($defaultCacheBudgetBytes) stays',
        );
      } else {
        budget = budgetRaw;
      }
    }
    return FaDriveConfig._(extensionId, budget);
  }
}

/// The product.json `driveSync:` block (gh-2618): the Files = Drive lazy
/// cross-device sync over the AIN platform drive routes. Unlike
/// [FaDriveConfig] (a JSR-extension cloud *browser*), this block turns the
/// sandbox itself into the synced surface through `DriveSyncEngine` in
/// lazy mode — bytes download only when something reads them.
///
/// Parsing follows the gh-2567 conventions: malformed entries are DROPPED
/// with a warning (the sync feature stays hidden), never a crashed boot.
/// The endpoint MUST be HTTPS (exfiltration gate, UT-SECRET-2).
final class FaDriveSyncConfig {
  const FaDriveSyncConfig._(
    this.endpoint,
    this.mode,
    this.cacheBudgetBytes,
    this.maxFileBytes,
  );

  static const defaultCacheBudgetBytes = 200 * 1024 * 1024;

  /// Per-file upload cap. Ticket #2618 / AIN card: **4 GiB default** — the
  /// real upload gate is the account quota (`quotaExceeded`), never a
  /// small fixed cap; a file above the platform cap stays local-only with
  /// the `tooLargeForDrive` badge.
  static const defaultMaxFileBytes = 4 * 1024 * 1024 * 1024;

  final Uri endpoint;

  /// `lazy` (default) records placeholders and hydrates on demand; `eager`
  /// keeps the byte-identical historical pull behaviour.
  final DriveSyncMode mode;

  final int cacheBudgetBytes;
  final int maxFileBytes;

  /// Parse-or-drop: null when the block is absent or malformed.
  static FaDriveSyncConfig? fromJson(
    Object? node, {
    void Function(String message)? onWarning,
  }) {
    void warn(String message) {
      if (onWarning != null) {
        onWarning(message);
      } else {
        developer.log(message, name: 'fa.product', level: 900);
      }
    }

    if (node == null) return null;
    if (node is! Map) {
      warn('product driveSync must be a map — ignoring drive sync');
      return null;
    }
    final uri = _parseEndpoint(node, warn);
    if (uri == null) return null;
    return FaDriveSyncConfig._(
      uri,
      _parseMode(node, warn),
      _parsePositiveInt(
        node,
        'cacheBudgetBytes',
        defaultCacheBudgetBytes,
        warn,
      ),
      _parsePositiveInt(node, 'maxFileBytes', defaultMaxFileBytes, warn),
    );
  }

  /// HTTPS-gated endpoint (I7: cleartext loopback is a dev-only concern of
  /// the platform client, not of a shipped product profile). `null` → the
  /// whole driveSync block is ignored (warned).
  static Uri? _parseEndpoint(Map node, void Function(String) warn) {
    final rawEndpoint = node['endpoint'];
    if (rawEndpoint is! String) {
      warn('product driveSync.endpoint must be a URI — ignoring drive sync');
      return null;
    }
    final uri = Uri.tryParse(rawEndpoint);
    if (uri == null || uri.scheme != 'https') {
      warn(
        'product driveSync.endpoint must be an HTTPS endpoint: '
        '$rawEndpoint — ignoring drive sync',
      );
      return null;
    }
    return uri;
  }

  /// Absent/unparsable mode keeps the lazy default (warned) — only the
  /// explicit `"eager"` string flips it.
  static DriveSyncMode _parseMode(Map node, void Function(String) warn) {
    final rawMode = node['mode'];
    if (rawMode == null) return DriveSyncMode.lazy;
    if (rawMode == 'eager') return DriveSyncMode.eager;
    if (rawMode != 'lazy') {
      warn(
        'product driveSync.mode must be "lazy" or "eager" '
        '(got: $rawMode) — the lazy default stays',
      );
    }
    return DriveSyncMode.lazy;
  }

  /// Absent keeps [fallback]; present-but-invalid keeps the fallback with a
  /// warning (the product still boots — the budget line is advisory).
  static int _parsePositiveInt(
    Map node,
    String key,
    int fallback,
    void Function(String) warn,
  ) {
    final raw = node[key];
    if (raw == null) return fallback;
    if (raw is! int || raw <= 0) {
      warn(
        'product driveSync.$key must be a positive integer — '
        'the default ($fallback) stays',
      );
      return fallback;
    }
    return raw;
  }
}
