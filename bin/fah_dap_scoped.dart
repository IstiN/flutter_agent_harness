/// Scoped DAP channel membership service (issue #1825): the union of
/// session / project / global / env stores, per-scope join & leave, the
/// passphrase→Keychain resolution chain, and the runtime overlay that
/// feeds the vendored hub client without touching its package.
///
/// Lives in `bin/` (dart:io): file stores and the macOS `security` CLI.
/// The pure algebra (records, union, parser, envelope) is in
/// `lib/src/hub/`.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:fa_hub_client/fa_hub_client.dart' as client;
import 'package:flutter_agent_harness/src/hub/dap_env_channels.dart';
import 'package:flutter_agent_harness/src/hub/dap_invite_import.dart';
import 'package:flutter_agent_harness/src/hub/dap_key_envelope.dart';
import 'package:flutter_agent_harness/src/hub/dap_membership.dart';
import 'package:flutter_agent_harness/src/plugins/plugin.dart'
    show PluginAppendSessionRecord, PluginReadSessionRecords;

typedef PassphraseSave = ({String passphrase, bool save});
typedef IntStringPair = (int, String);
typedef PrivHubClientSecret = ({String? priv, String? hubClientSecret});

/// The session custom-record type for session-scoped membership. Join
/// records carry the membership payload; leave records add `op: leave`
/// (the session tree is append-only — a leave is a tombstone).
const dapMembershipRecordType = 'dap_channel_membership';

/// The OS-secret-store seam for channel passphrases. Items are unique
/// per channel: `fa.dap.channel-key.<hubHost>.<channelId>` (AC13).
abstract interface class DapChannelKeychain {
  /// Reads the passphrase for [item], or null when absent/unavailable.
  Future<String?> read(String item);

  /// Saves [passphrase] under [item] (best-effort; failures are warnings,
  /// never a join blocker).
  Future<void> write(String item, String passphrase);
}

/// The per-channel Keychain item name (hub host included so the same
/// channel id on two hubs never collides).
String dapChannelKeychainItem(String hubUrl, String channelId) {
  final host = Uri.tryParse(hubUrl)?.host ?? hubUrl;
  return 'fa.dap.channel-key.$host.$channelId';
}

Future<String?> _readDapChannelKeychain(String item) async {
  final result = await Process.run('security', [
    'find-generic-password',
    '-s',
    item,
    '-w',
  ]);
  return _readDapKeychainResult(result);
}

String? _readDapKeychainResult(ProcessResult result) {
  if (result.exitCode != 0) return null;
  return _nonEmptyDapKeychainValue(result.stdout as String);
}

String? _nonEmptyDapKeychainValue(String output) {
  final value = output.trim();
  return value.isEmpty ? null : value;
}

/// macOS Keychain via the `security` CLI (first-class backend of the
/// card; Linux CI uses the env path instead — no Keychain dependency).
final class MacOsDapChannelKeychain implements DapChannelKeychain {
  const MacOsDapChannelKeychain();

  @override
  Future<String?> read(String item) async {
    try {
      return await _readDapChannelKeychain(item);
    } on Object {
      return null;
    }
  }

  @override
  Future<void> write(String item, String passphrase) async {
    await Process.run('security', [
      'add-generic-password',
      '-U',
      '-s',
      item,
      '-a',
      'fa',
      '-w',
      passphrase,
    ]);
  }
}

/// Interactive passphrase prompt: returns the passphrase, or null on
/// cancel. [offerSave] mirrors the "save to Keychain (default)" choice —
/// returning null save means "do not save".
typedef DapPassphrasePrompt =
    Future<PassphraseSave?> Function(String hubUrl, String channelId);

const _dapPassphraseRecovery =
    're-paste the original invite / fa dap import block to re-encrypt '
    'with a fresh passphrase, or set DAP_KEY_PASSPHRASE';

/// One join/leave operation's human-facing outcome.
final class DapScopedOutcome {
  const DapScopedOutcome(this.membership, this.warnings);

  /// The effective membership after the operation (null for a leave).
  final DapChannelMembership? membership;

  /// Loud one-line warnings (passphrase fallback, hub-down, keychain
  /// write failure) — never silent.
  final List<String> warnings;
}

/// The scoped membership store + runtime overlay manager.
final class DapScopedMemberships {
  DapScopedMemberships({
    required this.globalConfigFile,
    required this.globalChannelsFile,
    required this.overlayChannelsFile,
    this.projectFile,
    Map<String, String>? environment,
    this.appendSessionRecord,
    this.readSessionRecords,
    this.passphrasePrompt,
    this.keychain,
    this.onSecret,
    DateTime Function()? now,
    Future<String?> Function(int pid)? processIdentity,
  }) : environment = environment ?? Platform.environment,
       _now = now ?? (() => DateTime.now().toUtc()),
       processIdentity = processIdentity ?? processStartIdentity;

  /// `~/.dap/config.json` (legacy global room list + hub url).
  final String globalConfigFile;

  /// `~/.dap/channels.json` (legacy global channel key registry).
  final String globalChannelsFile;

  /// The RUNTIME channel-key file the vendored hub client is pointed at
  /// (via `DAP_CHANNELS_FILE`): seeded with the decrypted union at boot,
  /// it absorbs the client's own key writes so scoped joins never leak
  /// into the legacy global file. The name is STABLE per `$HOME`
  /// (atomically rewritten per seed, 0600, outside the repo) so runs
  /// never accumulate; [cleanupOverlay] deletes it on shutdown and
  /// [sweepLegacyOverlays] removes legacy per-pid leftovers.
  final String overlayChannelsFile;

  /// `<project>/.fah/dap.json` — MAY be committed (encrypted keys only).
  final String? projectFile;

  final Map<String, String> environment;
  final PluginAppendSessionRecord? appendSessionRecord;
  final PluginReadSessionRecords? readSessionRecords;

  /// Interactive prompt (null on headless — then NO prompts ever).
  final DapPassphrasePrompt? passphrasePrompt;

  /// OS secret store (macOS Keychain); null disables that chain step.
  final DapChannelKeychain? keychain;

  /// Host redaction hook (gh-1888 review, AC8/AC14): invoked with every
  /// plaintext secret that enters memory — decrypted channel keys, hub
  /// client secrets, auto-provisioned passphrases — so the host can
  /// register it with the secret redaction pipeline. Never throws.
  final void Function(String value)? onSecret;

  final DateTime Function() _now;

  /// The process-start identity probe (issue #1898): the guard records
  /// the writer's identity so a sweep can tell a live owner from a
  /// recycled pid. Injectable for tests; defaults to
  /// [processStartIdentity]. Null = probe failure (keep-on-doubt).
  final Future<String?> Function(int pid) processIdentity;

  /// Lazily loaded union (invalidated on every mutation).
  DapMembershipUnion? _union;

  /// Plaintext keys that could not be persisted (no passphrase anywhere
  /// in the chain): kept ONLY in memory for this run — never on disk.
  final Map<String, String> _memoryOnlyKeys = {};

  /// Hub client secrets that could not be encrypted at rest (no
  /// passphrase) or belong to the legacy GLOBAL scope (whose files have
  /// no per-hub credential field) — memory only, with a loud warning.
  final Map<String, String> _memoryOnlySecrets = {};

  /// Loud warnings from the last load (bad passphrase, malformed store).
  final List<String> loadWarnings = [];

  /// The membership identity url: the strict invite parser keeps the
  /// `?channel=` query in hubUrl, but a bare-id join on the same hub
  /// must dedup/leave against the SAME key — strip it everywhere.
  static String normalizeHubUrl(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null) return url;
    final params = Map<String, String>.from(uri.queryParameters)
      ..remove('channel');
    // NOTE: queryParameters: null means "keep the old query" to
    // Uri.replace — an EMPTY map strips `channel` but leaves a bare
    // trailing '?', so drop that too (dedup/leave compare strings).
    final out = uri.replace(queryParameters: params).toString();
    return out.endsWith('?') ? out.substring(0, out.length - 1) : out;
  }

  String? get _envPassphrase {
    final value = environment['DAP_KEY_PASSPHRASE'];
    return value == null || value.isEmpty ? null : value;
  }

  String get _configuredHubUrl {
    final config = client.readDapConfig(globalConfigFile);
    final url = config['url'];
    if (url is String && url.isNotEmpty) return normalizeHubUrl(url);
    final envUrl = environment['DAP_HUB_URL'];
    if (envUrl != null && envUrl.isNotEmpty) return normalizeHubUrl(envUrl);
    return client.defaultDapUrl;
  }

  /// The hub a bare channel id joins on (the `/network` parser input).
  String get defaultHubUrl => _configuredHubUrl;

  /// The hub the LIVE connection should dial for the effective
  /// memberships: when the configured hub is just the zero-config local
  /// default and memberships point elsewhere (the usual invite flow),
  /// the most recently joined membership's hub wins. An EXPLICITLY
  /// configured hub is always respected (null = keep it).
  Future<String?> preferredBootHub() async {
    final effective = await union().then((u) => u.effective());
    if (effective.isEmpty) return null;
    if (_configuredHubUrl != client.defaultDapUrl) return null;
    var latest = effective.first;
    for (final m in effective.skip(1)) {
      if (m.joinedAt.isAfter(latest.joinedAt)) latest = m;
    }
    return latest.hubUrl;
  }

  // ---- loading ----

  /// Loads (or returns the cached) union of every scope + the env layer.
  Future<DapMembershipUnion> union() async {
    final cached = _union;
    if (cached != null) return cached;
    loadWarnings.clear();
    final all = <DapChannelMembership>[
      ...await _loadGlobal(),
      ...await _loadProject(),
      ...await _loadSession(),
      ..._loadEnv(),
    ];
    // AC8/AC14 register-time contract: a plaintext key that just entered
    // memory through this load is registered BEFORE union() returns, so
    // EVERY consumer (`publicChannelFor`, `privateChannelKeyMissing`,
    // `preferredBootMembership`, `seedOverlay`, `runtimeEffective`) is
    // covered. The previous registration points (`_runtimeSecret` via
    // seedOverlay/runtimeEffective) ride the unawaited boot connect, so
    // a direct union read raced the boot and could surface an unmasked
    // plaintext key (gh-219 CI-red). `dapkey1.` envelopes are not secret
    // material in memory — they register after decryption instead.
    for (final m in all) {
      final priv = m.priv;
      if (priv != null && priv.isNotEmpty && !isEncryptedChannelPriv(priv)) {
        onSecret?.call(priv);
      }
      final clientSecret = m.hubClientSecret;
      if (clientSecret != null &&
          clientSecret.isNotEmpty &&
          !isEncryptedChannelPriv(clientSecret)) {
        onSecret?.call(clientSecret);
      }
    }
    return _union = DapMembershipUnion(all);
  }

  Future<List<DapChannelMembership>> _loadGlobal() async {
    final config = client.readDapConfig(globalConfigFile);
    final rooms = [
      for (final c in (config['channels'] as List? ?? const []))
        if (c is String && c.isNotEmpty) c,
    ];
    return _loadLegacyKeys(globalChannelsFile, rooms, _configuredHubUrl);
  }

  /// The legacy global shape: room names from config + the key registry
  /// (both are auto-joined by the vendored client today).
  Future<List<DapChannelMembership>> _loadLegacyKeys(
    String file,
    List<String> rooms,
    String hubUrl,
  ) async {
    final keys = await client.loadChannelKeys(file);
    final names = {...rooms, ...keys.keys};
    return [
      for (final name in names)
        DapChannelMembership(
          hubUrl: hubUrl,
          channelId: name,
          scope: DapChannelScope.global,
          joinedAt: _now(),
          pub: keys[name]?.pub,
          priv: keys[name]?.priv,
        ),
    ];
  }

  Future<List<DapChannelMembership>> _loadProject() async {
    final file = projectFile;
    if (file == null) return const [];
    final Object? decoded;
    try {
      decoded = jsonDecode(await File(file).readAsString());
    } on Object {
      return const [];
    }
    if (decoded is! Map) return const [];
    final list = decoded['channels'];
    if (list is! List) return const [];
    // Per-entry resilience, exactly like [_loadSession]: ONE malformed
    // record (e.g. an older record missing the required `scope` field)
    // warns loudly and is skipped — a half-corrupt `.fah/dap.json` after
    // a bad merge must never silently unjoin every channel.
    final memberships = <DapChannelMembership>[];
    for (final entry in list) {
      try {
        if (entry is! Map) throw const FormatException('not an object');
        memberships.add(
          DapChannelMembership.fromJson(
            entry.cast<String, Object?>(),
          ).withScope(DapChannelScope.project),
        );
      } on Object {
        loadWarnings.add('dap: skipped a malformed project membership');
      }
    }
    return memberships;
  }

  /// Session records fold in order: join adds, `op: leave` tombstones
  /// remove (E1/E5 — branch-scoped, append-only).
  Future<List<DapChannelMembership>> _loadSession() async {
    final read = readSessionRecords;
    if (read == null) return const [];
    final records = await read(dapMembershipRecordType);
    final byKey = <String, DapChannelMembership>{};
    for (final data in records) {
      try {
        if (data['op'] == 'leave') {
          byKey.remove('${data['hubUrl']}\n${data['channelId']}');
          continue;
        }
        final membership = DapChannelMembership.fromJson(
          data,
        ).withScope(DapChannelScope.session);
        byKey[membership.key] = membership;
      } on Object {
        loadWarnings.add('dap: skipped a malformed session membership');
      }
    }
    return byKey.values.toList();
  }

  List<DapChannelMembership> _loadEnv() {
    final result = parseDapEnvChannels(
      environment['DAP_CHANNELS_JSON'],
      defaultHubUrl: environment['DAP_HUB_URL'],
      joinedAt: _now(),
    );
    loadWarnings.addAll(result.warnings);
    return result.memberships;
  }

  // ---- passphrases ----

  /// The resolution chain (AC13/AC14): env → per-channel Keychain → ONE
  /// interactive prompt (save-to-Keychain default). Headless without env
  /// and Keychain returns null — the caller proceeds with a loud warning
  /// and never prompts.
  ///
  /// Imports alone set [autoProvision]: with no env passphrase or stored
  /// item, a usable Keychain receives a generated passphrase before the
  /// prompt fallback. Decryption NEVER auto-provisions; a fresh passphrase
  /// cannot open envelopes imported from another machine.
  Future<String?> _resolvePassphrase(
    String hubUrl,
    String channelId, {
    bool autoProvision = false,
  }) async {
    final env = _envPassphrase;
    if (env != null) return env;
    final item = dapChannelKeychainItem(hubUrl, channelId);
    final store = keychain;
    final stored = await store?.read(item);
    if (stored != null && stored.isNotEmpty) return stored;
    if (autoProvision) {
      final generated = await _autoProvisionPassphrase(store, item);
      if (generated != null) return generated;
    }
    return _promptForPassphrase(hubUrl, channelId, item, store);
  }

  Future<String?> _autoProvisionPassphrase(
    DapChannelKeychain? store,
    String item,
  ) async {
    if (store == null) return null;
    final random = Random.secure();
    final generated = base64UrlEncode(
      List<int>.generate(32, (_) => random.nextInt(256)),
    ).replaceAll('=', '');
    try {
      await store.write(item, generated);
      onSecret?.call(generated);
      return generated;
    } on Object {
      // An unavailable/unwritable store is equivalent to no Keychain:
      // discard the unrecoverable generated value and use the fallback.
      loadWarnings.add(
        'dap: could not save an auto-generated passphrase to Keychain',
      );
      return null;
    }
  }

  Future<String?> _promptForPassphrase(
    String hubUrl,
    String channelId,
    String item,
    DapChannelKeychain? store,
  ) async {
    final prompt = passphrasePrompt;
    if (prompt == null) return null;
    final answer = await prompt(hubUrl, channelId);
    if (answer == null || answer.passphrase.isEmpty) return null;
    await _savePromptPassphrase(store, item, answer.passphrase, answer.save);
    return answer.passphrase;
  }

  Future<void> _savePromptPassphrase(
    DapChannelKeychain? store,
    String item,
    String passphrase,
    bool save,
  ) async {
    if (!save || store == null) return;
    try {
      await store.write(item, passphrase);
    } on Object {
      loadWarnings.add('dap: could not save the passphrase to Keychain');
    }
  }

  /// Decrypts a stored priv for the runtime union. Plaintext passes
  /// through (pure-env path); an undecryptable envelope warns and drops
  /// the key material (membership stays — rejoin can fix it).
  Future<String?> _runtimePriv(DapChannelMembership m) =>
      _runtimeSecret(m, m.priv);

  Future<String?> _runtimeSecret(DapChannelMembership m, String? stored) async {
    final priv = stored;
    if (priv == null) return null;
    if (!isEncryptedChannelPriv(priv)) {
      // The pure-env plaintext path is first-class: pass through
      // unchanged. The value is registered with the redaction pipeline
      // (the whole DAP_CHANNELS_JSON / DAP_CLIENT_SECRET env value was
      // registered at startup; belt-and-braces for individually held
      // plaintext).
      onSecret?.call(priv);
      return priv;
    }
    final passphrase = await _resolvePassphrase(m.hubUrl, m.channelId);
    if (passphrase == null) {
      loadWarnings.add(
        'dap: #${m.channelId} key is encrypted but no passphrase is '
        'available — joined without keys; $_dapPassphraseRecovery',
      );
      return null;
    }
    try {
      final clear = await decryptChannelPriv(priv, passphrase);
      // A plaintext key just entered memory — it must be masked from
      // tool results / session JSONL like any other secret (AC8/AC14).
      onSecret?.call(clear);
      return clear;
    } on FormatException catch (e) {
      loadWarnings.add(
        'dap: #${m.channelId}: ${e.message}; $_dapPassphraseRecovery',
      );
      return null;
    }
  }

  // ---- runtime overlay ----

  /// Rewrites the runtime overlay with the union's decrypted keys and
  /// returns the effective memberships (for the live join loop).
  Future<List<DapChannelMembership>> seedOverlay() async {
    final effective = await union().then((u) => u.effective());
    final keys = <String, Map<String, String>>{};
    for (final m in effective) {
      final priv = await _runtimePriv(m);
      final pub = m.pub;
      if (priv != null && pub != null) {
        keys[m.channelId] = {'pub': pub, 'priv': priv};
      }
    }
    // The overlay is shared by all agents under one $HOME. A tiny pid
    // guard (no secret content) lets clean shutdown remove it only when
    // no other live agent still depends on it.
    await _registerOverlayGuard();
    try {
      await _sweepStaleOverlayGuards();
    } on Object {
      // Hygiene is best-effort; seeding the current keys still proceeds.
    }
    await _writeJsonAtomic(overlayChannelsFile, keys, mode0600: true);
    return effective;
  }

  /// Drops the cached union (session records arrive AFTER the boot
  /// overlay seed — the first drain must re-read them, AC3).
  void invalidateCache() => _union = null;

  /// Best-effort deletes the runtime overlay file on clean host teardown.
  /// A live guard belonging to another agent keeps the shared file in
  /// place; dead guards are reclaimed. Any listing/probe failure fails
  /// closed (the overlay stays and is rewritten 0600 on the next boot).
  Future<void> cleanupOverlay() async {
    try {
      final ownGuard = File(_overlayGuardFile);
      if (await ownGuard.exists()) await ownGuard.delete();
      if (await _sweepStaleOverlayGuards()) return;
      final file = File(overlayChannelsFile);
      if (await file.exists()) await file.delete();
    } on Object {
      // Best-effort only — see the doc comment.
    }
  }

  String get _overlayGuardFile => '$overlayChannelsFile.$pid.guard';

  Future<void> _registerOverlayGuard() async {
    try {
      final guard = File(_overlayGuardFile);
      await guard.parent.create(recursive: true);
      // The guard carries pid + process-start identity (no secret
      // material): a later sweep compares the recorded identity with the
      // live pid's, so a crashed agent's recycled pid no longer pins the
      // overlay (issue #1898). A probe failure writes the legacy
      // pid-only shape, which sweeps keep on doubt.
      final identity = await processIdentity(pid) ?? '';
      await guard.writeAsString('$pid $identity\n', flush: true);
    } on Object {
      // A missing guard must never block channel boot. Other guards still
      // protect cleanup, and the next successful boot retries registration.
    }
  }

  /// Removes dead sibling guards and returns true when a LIVE sibling (or
  /// a guard whose deletion failed) requires the overlay to be preserved.
  /// A live pid whose recorded guard identity differs from its CURRENT
  /// process-start identity is a recycled pid (the writer crashed and an
  /// unrelated process took the pid over) — that guard is reclaimed.
  Future<bool> _sweepStaleOverlayGuards() async {
    final dir = File(overlayChannelsFile).parent;
    if (!await dir.exists()) return false;
    final prefix = '${File(overlayChannelsFile).uri.pathSegments.last}.';
    var keepOverlay = false;
    await for (final entity in dir.list()) {
      if (entity is! File || entity.path == _overlayGuardFile) continue;
      final name = entity.uri.pathSegments.last;
      if (!name.startsWith(prefix) || !name.endsWith('.guard')) continue;
      keepOverlay = await _sweepOverlayGuard(entity) || keepOverlay;
    }
    return keepOverlay;
  }

  /// The per-guard verdict: true when [entity] must keep the overlay
  /// alive. Deletion failures fail closed (keep), like every probe.
  Future<bool> _sweepOverlayGuard(File entity) async {
    try {
      final guard = await _readOverlayGuard(entity);
      if (guard == null) return false;
      final (guardPid, guardIdentity) = guard;
      if (!(await _pidAlive(guardPid))) {
        await entity.delete();
        return false;
      }
      if (await _isLiveGuardOwner(guardPid, guardIdentity)) return true;
      await entity.delete(); // recycled pid: writer is gone (issue #1898)
      return false;
    } on Object {
      return true; // keep-on-doubt, same as a live-pid probe
    }
  }

  /// Parses a sibling guard file into `(pid, identity)`; null when it is
  /// not one of ours (foreign name or a non-numeric pid — left for a
  /// human, like the unparseable names before).
  Future<IntStringPair?> _readOverlayGuard(File entity) async {
    final name = entity.uri.pathSegments.last;
    final prefix = '${File(overlayChannelsFile).uri.pathSegments.last}.';
    if (!name.startsWith(prefix) || !name.endsWith('.guard')) return null;
    final pidText = name.substring(prefix.length, name.length - 6);
    return _parseOverlayGuard(pidText, await entity.readAsString());
  }

  /// True when the live process with [pid] is provably the same
  /// incarnation that wrote the guard. Every uncertain answer — empty
  /// legacy token, probe failure, unknown token shape — is a live owner.
  Future<bool> _isLiveGuardOwner(int pid, String recorded) async {
    if (recorded.isEmpty) return true; // legacy pid-only guard
    final current = await processIdentity(pid);
    if (current == null || current == recorded) return true;
    return !_isRecycledPidEvidence(recorded, current);
  }

  /// True only on CERTAIN recycle evidence: both tokens are shapes this
  /// build mints and they differ. Anything less keeps the overlay.
  static bool _isRecycledPidEvidence(String recorded, String current) =>
      _isKnownIdentityShape(recorded) &&
      _isKnownIdentityShape(current) &&
      recorded != current;

  /// True for an identity token this build mints (`s<ticks>` from
  /// `/proc` or `e<epoch>` from `ps lstart`). Anything else is treated
  /// as unknown-format evidence and kept on doubt.
  static bool _isKnownIdentityShape(String token) =>
      RegExp(r'^[se]\d+$').hasMatch(token);

  /// Parses a guard file into `(pid, identity)`; null when the pid is not
  /// a number (left for a human, like the unparseable names before).
  static IntStringPair? _parseOverlayGuard(String pidText, String content) {
    final guardPid = int.tryParse(pidText);
    if (guardPid == null) return null;
    final parts = content.trim().split(' ');
    final identity = parts.length > 1 && parts.first == pidText
        ? parts.sublist(1).join(' ')
        : '';
    return (guardPid, identity);
  }

  /// Best-effort removes legacy per-pid overlay files
  /// (`channels-<pid>.json`, the pre-stable-name shape) left behind by
  /// crashed or older runs in [runtimeDir]. A file whose pid is still
  /// alive is kept — it may belong to a concurrently running agent.
  /// The stable [DapScopedMemberships.overlayChannelsFile] name is never
  /// touched.
  static Future<void> sweepLegacyOverlays(String runtimeDir) async {
    try {
      final dir = Directory(runtimeDir);
      if (!await dir.exists()) return;
      await for (final entity in dir.list()) {
        if (entity is! File) continue;
        final name = entity.uri.pathSegments.last;
        final pidText = _legacyOverlayPid(name);
        if (pidText == null) continue;
        if (await _pidAlive(int.tryParse(pidText) ?? -1)) continue;
        await entity.delete();
      }
    } on Object {
      // Sweeping is hygiene, never a boot blocker.
    }
  }

  /// The pid embedded in a legacy `channels-<pid>.json` name, or null for
  /// any other shape (including the stable `channels.json`).
  static String? _legacyOverlayPid(String name) {
    if (!name.startsWith('channels-') || !name.endsWith('.json')) {
      return null;
    }
    final middle = name.substring('channels-'.length, name.length - 5);
    return int.tryParse(middle) == null ? null : middle;
  }

  static Future<bool> _pidAlive(int pid) async {
    if (pid <= 0) return false;
    if (Platform.isLinux) return Directory('/proc/$pid').exists();
    try {
      final result = await Process.run('kill', ['-0', '$pid']);
      return result.exitCode == 0;
    } on Object {
      return true; // unknown — keep the file rather than delete live keys
    }
  }

  /// The process-start identity of [pid], or null when it cannot be
  /// determined (callers keep the file — keep-on-doubt). Two incarnations
  /// of one pid ALWAYS have different identities, which is what lets the
  /// overlay sweep tell a live owner from a recycled pid (issue #1898).
  /// The token is process metadata only — never secret material.
  static Future<String?> processStartIdentity(int pid) async {
    if (pid <= 0) return null;
    if (Platform.isLinux) return _linuxProcStartIdentity(pid);
    try {
      final result = await Process.run('ps', ['-p', '$pid', '-o', 'lstart=']);
      if (result.exitCode != 0) return null;
      return psLstartIdentity(result.stdout as String);
    } on Object {
      return null;
    }
  }

  /// Linux: field 22 of `/proc/<pid>/stat` — the start time in clock
  /// ticks since boot, monotonic across pid reuse within one boot. The
  /// `comm` field may contain spaces/parens, so parsing starts after the
  /// LAST ')'.
  static String? _linuxProcStartIdentity(int pid) {
    try {
      final stat = File('/proc/$pid/stat').readAsStringSync();
      final rest = stat.substring(stat.lastIndexOf(')') + 2);
      final fields = rest.split(' ');
      return fields.length > 19 ? 's${fields[19]}' : null;
    } on Object {
      return null;
    }
  }

  /// macOS (and any `ps` with `lstart`): the absolute start time rendered
  /// in the C locale as `Tue Oct 13 13:35:05 2026` (weekday month day
  /// time year; single-digit days are space-padded). Parsing it into an
  /// epoch second makes the token immune to timezone/DST shifts between
  /// guard write and sweep; an unparseable (non-C locale) output returns
  /// null — keep-on-doubt.
  static String? psLstartIdentity(String lstart) {
    const months = {
      'Jan': 1,
      'Feb': 2,
      'Mar': 3,
      'Apr': 4,
      'May': 5,
      'Jun': 6,
      'Jul': 7,
      'Aug': 8,
      'Sep': 9,
      'Oct': 10,
      'Nov': 11,
      'Dec': 12,
    };
    final m = RegExp(
      r'^\w{3} (\w{3}) +(\d{1,2}) (\d{2}):(\d{2}):(\d{2}) (\d{4})$',
    ).firstMatch(lstart.trim());
    final month = m == null ? null : months[m.group(1)];
    if (month == null) return null;
    try {
      final start = DateTime(
        int.parse(m!.group(6)!),
        month,
        int.parse(m.group(2)!),
        int.parse(m.group(3)!),
        int.parse(m.group(4)!),
        int.parse(m.group(5)!),
      );
      return 'e${start.millisecondsSinceEpoch ~/ 1000}';
    } on Object {
      return null;
    }
  }

  /// The effective union with DECRYPTED key material, for the live
  /// client join loop (plaintext exists only in memory / the runtime
  /// overlay). Undecryptable channels stay joined keyless with a loud
  /// warning (primary job proceeds).
  Future<List<DapChannelMembership>> runtimeEffective() async {
    final effective = await union().then((u) => u.effective());
    return [
      for (final m in effective)
        DapChannelMembership(
          hubUrl: m.hubUrl,
          channelId: m.channelId,
          scope: m.scope,
          joinedAt: m.joinedAt,
          pub: m.pub,
          priv: m.priv != null ? await _runtimePriv(m) : _memoryOnlyKeys[m.key],
          agentName: m.agentName,
          agentInstance: m.agentInstance,
          hubClientSecret: m.hubClientSecret != null
              ? await _runtimeSecret(m, m.hubClientSecret)
              : _memoryOnlySecrets[m.key],
        ),
    ];
  }

  /// The membership the LIVE boot connection should dial, decrypted
  /// credentials included: same rule as [preferredBootHub] (only when
  /// the configured hub is the zero-config local default), but carries
  /// the enrolled agent name + instance + hub client secret so the same
  /// name-bound credential and Ed25519 identity return after a restart.
  Future<DapChannelMembership?> preferredBootMembership() async {
    final effective = await runtimeEffective();
    if (effective.isEmpty) return null;
    if (_configuredHubUrl != client.defaultDapUrl) return null;
    var latest = effective.first;
    for (final m in effective.skip(1)) {
      if (m.joinedAt.isAfter(latest.joinedAt)) latest = m;
    }
    return latest;
  }

  /// Whether inbound frames for `(hubUrl, channelId)` should still reach
  /// the agent — the live LEAVE filter (AC4): leaving the last scope
  /// stops delivery immediately, before the next boot's re-seed.
  Future<bool> acceptsChannel(String hubUrl, String channelId) async {
    final effective = await union().then((u) => u.effective());
    return effective.any((m) => m.hubUrl == hubUrl && m.channelId == channelId);
  }

  // ---- join / leave ----

  /// Joins [invite] at [scope] and persists per the scope's rules:
  /// session → custom record (encrypted priv), project → `.fah/dap.json`
  /// (encrypted priv, committable), global → the legacy `~/.dap` files
  /// (unchanged mechanism, `fa dap import` semantics).
  Future<DapScopedOutcome> join(
    DapInviteImport invite,
    DapChannelScope scope, {
    String? agentName,
    String? agentInstance,
    String? hubClientSecret,
  }) async {
    final membership = DapChannelMembership(
      hubUrl: normalizeHubUrl(invite.hubUrl),
      channelId: invite.channel,
      scope: scope,
      joinedAt: _now(),
      pub: invite.pub,
      priv: invite.priv,
      agentName: agentName,
      agentInstance: agentInstance,
      hubClientSecret: hubClientSecret,
    );
    final outcome = scope == DapChannelScope.global
        ? await _globalJoin(invite, membership, hubClientSecret)
        : await _scopedJoin(invite, membership, hubClientSecret);
    _union = null;
    return outcome;
  }

  Future<DapScopedOutcome> _globalJoin(
    DapInviteImport invite,
    DapChannelMembership membership,
    String? hubClientSecret,
  ) async {
    final warnings = <String>[];
    // The legacy global import path (byte-equivalent effective
    // membership with `fa dap import`, REG-*).
    final priv = invite.priv;
    if (invite.pub != null && priv != null) {
      await client.persistChannelKeys(
        globalChannelsFile,
        invite.channel,
        client.ChannelKeys(pub: invite.pub!, priv: priv),
      );
      // The deviation from the v3 encrypted-everywhere stance is
      // deliberate and now loud: the legacy global file has no envelope
      // field and REG-* pins byte-equivalence with `fa dap import`.
      warnings.add(
        'dap: global scope persists the #${invite.channel} key as '
        'PLAINTEXT in ~/.dap/channels.json — byte-equivalent with '
        '`fa dap import` (the legacy store has no envelope field). '
        'Pick session/project scope for passphrase-encrypted keys.',
      );
    }
    await client.persistDapConfig(
      channels: [invite.channel],
      file: globalConfigFile,
    );
    final config = client.readDapConfig(globalConfigFile);
    if (config['url'] is! String || (config['url'] as String).isEmpty) {
      await client.persistDapConfig(url: invite.hubUrl, file: globalConfigFile);
    }
    if (hubClientSecret != null) {
      // The legacy global files carry ONE clientSecret for the default
      // hub — writing a foreign hub's name-bound credential there
      // would break the default connection. Memory only, honestly.
      _memoryOnlySecrets[membership.key] = hubClientSecret;
      warnings.add(
        'dap: hub credential for #${invite.channel} is kept in memory '
        'only at global scope — after a restart re-paste the DAP block '
        'or export DAP_CLIENT_SECRET / DAP_AGENT_NAME',
      );
    }
    return DapScopedOutcome(membership, warnings);
  }

  Future<DapScopedOutcome> _scopedJoin(
    DapInviteImport invite,
    DapChannelMembership membership,
    String? hubClientSecret,
  ) async {
    final warnings = <String>[];
    final secrets = await _scopedSecretsForStorage(
      invite,
      membership,
      hubClientSecret,
      warnings,
    );
    final stored = DapChannelMembership(
      hubUrl: membership.hubUrl,
      channelId: membership.channelId,
      scope: membership.scope,
      joinedAt: membership.joinedAt,
      pub: membership.pub,
      priv: secrets.priv,
      agentName: membership.agentName,
      agentInstance: membership.agentInstance,
      hubClientSecret: secrets.hubClientSecret,
    );
    await _persistScopedJoin(stored);
    return DapScopedOutcome(stored, warnings);
  }

  Future<PrivHubClientSecret> _scopedSecretsForStorage(
    DapInviteImport invite,
    DapChannelMembership membership,
    String? hubClientSecret,
    List<String> warnings,
  ) async {
    // Encrypted-at-rest for session/project (v3): no passphrase → the
    // key stays in MEMORY for this run, never plaintext on disk.
    final priv = invite.priv;
    if (priv == null && hubClientSecret == null) {
      return (priv: null, hubClientSecret: null);
    }
    final passphrase = await _resolvePassphrase(
      invite.hubUrl,
      invite.channel,
      autoProvision: true,
    );
    if (passphrase == null) {
      return _keepScopedSecretsInMemory(
        membership,
        priv,
        hubClientSecret,
        warnings,
      );
    }
    return (
      priv: priv == null ? null : await encryptChannelPriv(priv, passphrase),
      hubClientSecret: hubClientSecret == null
          ? null
          : await encryptChannelPriv(hubClientSecret, passphrase),
    );
  }

  PrivHubClientSecret _keepScopedSecretsInMemory(
    DapChannelMembership membership,
    String? priv,
    String? hubClientSecret,
    List<String> warnings,
  ) {
    if (priv != null) {
      warnings.add(
        'dap: no passphrase (DAP_KEY_PASSPHRASE / Keychain / prompt) — '
        '#${membership.channelId} key is kept in memory only this run; '
        '$_dapPassphraseRecovery',
      );
      _memoryOnlyKeys[membership.key] = priv;
      onSecret?.call(priv);
    }
    if (hubClientSecret != null) {
      warnings.add(
        'dap: no passphrase — the hub credential for '
        '#${membership.channelId} is kept in memory only this run; '
        '$_dapPassphraseRecovery',
      );
      _memoryOnlySecrets[membership.key] = hubClientSecret;
      onSecret?.call(hubClientSecret);
    }
    return (priv: null, hubClientSecret: null);
  }

  Future<void> _persistScopedJoin(DapChannelMembership membership) async {
    if (membership.scope == DapChannelScope.session) {
      final append = appendSessionRecord;
      if (append != null) {
        await append(dapMembershipRecordType, membership.toJson());
      }
      return;
    }
    await _projectJoin(membership);
  }

  Future<void> _projectJoin(DapChannelMembership membership) async {
    final file = projectFile;
    if (file == null) return;
    final existing = await _loadProject();
    final byKey = {for (final m in existing) m.key: m};
    byKey[membership.key] = membership;
    await _writeJsonAtomic(file, {
      'channels': [for (final m in byKey.values) m.toJson()],
    });
  }

  /// Leaves `(hubUrl, channelId)` at [scope]; other scopes keep the
  /// channel alive (E1). Session leaves are tombstone records.
  Future<void> leave(
    String hubUrl,
    String channelId,
    DapChannelScope scope,
  ) async {
    switch (scope) {
      case DapChannelScope.session:
        final append = appendSessionRecord;
        if (append != null) {
          await append(dapMembershipRecordType, {
            'op': 'leave',
            'hubUrl': hubUrl,
            'channelId': channelId,
          });
        }
      case DapChannelScope.project:
        final file = projectFile;
        if (file != null) {
          final existing = await _loadProject();
          await _writeJsonAtomic(file, {
            'channels': [
              for (final m in existing)
                if (!(m.hubUrl == hubUrl && m.channelId == channelId))
                  m.toJson(),
            ],
          });
        }
      case DapChannelScope.global:
        await _globalLeave(hubUrl, channelId);
    }
    _union = null;
  }

  Future<void> _globalLeave(String hubUrl, String channelId) async {
    // Config room list: read-modify-write (the persist helper only adds).
    final config = client.readDapConfig(globalConfigFile);
    final rooms = [
      for (final c in (config['channels'] as List? ?? const []))
        if (c is String && c != channelId) c,
    ];
    config['channels'] = rooms;
    await _writeJsonAtomic(globalConfigFile, config, mode0600: true);
    // Key registry: dropping the key stops the legacy auto-join too.
    final keys = await client.loadChannelKeys(globalChannelsFile);
    keys.remove(channelId);
    await _writeJsonAtomic(globalChannelsFile, {
      for (final entry in keys.entries)
        entry.key: {'pub': entry.value.pub, 'priv': entry.value.priv},
    }, mode0600: true);
  }

  /// The invite string for `copy invite` (E6): private channels with a
  /// keypair reproduce the app form; keyless/public produces the bare
  /// URL. Encrypted stored privs are decrypted for the copy (the user
  /// explicitly exports the secret) — or the copy fails loudly.
  Future<String> copyInvite(DapChannelMembership membership) async {
    final base = membership.hubUrl.contains('channel=')
        ? membership.hubUrl
        : '${membership.hubUrl}${membership.hubUrl.contains('?') ? '&' : '?'}channel=${membership.channelId}';
    final priv = await _runtimePriv(membership);
    final pub = membership.pub;
    if (priv != null && pub != null) {
      return '$base#pub=$pub&priv=$priv';
    }
    return base;
  }

  // ---- io helpers ----

  static Future<void> _writeJsonAtomic(
    String file,
    Object? value, {
    bool mode0600 = false,
  }) async {
    final target = File(file);
    final parent = target.parent;
    if (!await parent.exists()) await parent.create(recursive: true);
    final tmp = File('$file.tmp');
    await tmp.writeAsString(
      '${const JsonEncoder.withIndent('  ').convert(value)}\n',
      flush: true,
    );
    await tmp.rename(file);
    if (mode0600) {
      try {
        await Process.run('chmod', ['600', file]);
      } on Object {
        // No chmod here: keep the content, keep the umask mode.
      }
    }
  }
}

/// Identity key path for scoped (enrolled-credential) connections.
///
/// The vendored default (`~/.dap/keys/fah/<name>.key`) is shared by EVERY
/// process using the same display name, and the hub evicts the previous
/// connection of an agent id: two projects enrolled as `public-agent`
/// kept kicking each other offline — inbound arrived only right after a
/// reconnect, sends reported "hub is not connected yet" (gh-1825).
/// By default scoped identities are therefore per PROJECT: stable across
/// restarts (offline mailbox preserved), distinct across working directories.
/// A nonempty [instanceId] replaces the project input with a stable,
/// project-independent identity discriminator, allowing independent agents
/// with the same display name to stay connected simultaneously. Null/empty
/// preserves the legacy path byte-for-byte. An explicit `DAP_KEY_PATH` /
/// `hub.keyPath` is always respected verbatim.
String scopedIdentityKeyPath({
  required String defaultKeyPath,
  required bool explicitKeyPath,
  required String projectCwd,
  String? instanceId,
}) {
  if (explicitKeyPath) return defaultKeyPath;
  final identityScope = instanceId == null || instanceId.isEmpty
      ? projectCwd
      : instanceId;
  final digest = sha256
      .convert(utf8.encode(identityScope))
      .toString()
      .substring(0, 10);
  return defaultKeyPath.endsWith('.key')
      ? '${defaultKeyPath.substring(0, defaultKeyPath.length - 4)}'
            '-$digest.key'
      : '$defaultKeyPath-$digest.key';
}
