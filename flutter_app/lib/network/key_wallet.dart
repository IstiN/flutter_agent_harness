// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// Device-only key wallet for fa_network.
///
/// Contents (JSON v1): the device identity X25519 keypair, per-channel
/// X25519 keypairs keyed `'<networkId>/<channel>'`, per-network join
/// metadata keyed `'<networkId>'`, and the signed-in ai-native account
/// (OAuth tokens — device-only like the keys, an extension of the I1
/// invariant). fa_network session tokens are NEVER stored here
/// (memory-only per contract E7).
///
/// Invariant I2: key material is never logged — nothing in this file
/// prints or logs `priv` values.
library;

import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:fa_ui/fa_ui.dart' show KeychainStore;
// The harness barrel pulls dart:io transitively; the ExecutionEnv interface
// itself is pure Dart, so import it directly to keep lib/network web-safe.
// ignore: implementation_imports
import 'package:flutter_agent_harness/src/env/execution_env.dart';

import 'envelope_codec.dart';
import 'models.dart';

typedef PubPriv = ({String pub, String priv});

/// Storage abstraction for [KeyWallet]: one JSON document in, one out.
abstract interface class WalletBackend {
  /// The stored wallet JSON, or `null` when nothing was stored yet.
  Future<String?> read();

  /// Persists [json], replacing any previous content.
  Future<void> write(String json);
}

/// Stores the wallet in the platform keychain via fa_ui's [KeychainStore].
///
/// [KeychainStore] has no interface, so the three operations are injected
/// as closures (defaulting to a real [KeychainStore] instance) — tests
/// inject in-memory fakes.
final class KeychainWalletBackend implements WalletBackend {
  /// Creates a backend; with no closures injected, a real [KeychainStore]
  /// is used.
  KeychainWalletBackend({
    Future<Map<String, String>> Function()? readAll,
    Future<bool> Function(String name, String value)? setValue,
    Future<bool> Function(String name)? deleteValue,
  }) : _readAll = readAll ?? const KeychainStore().readAll,
       _setValue = setValue ?? const KeychainStore().set,
       _deleteValue = deleteValue ?? const KeychainStore().delete;

  /// The keychain entry name the wallet JSON is stored under.
  static const storageName = 'fa_network_wallet';

  final Future<Map<String, String>> Function() _readAll;
  final Future<bool> Function(String name, String value) _setValue;
  // ignore: unused_field -- kept for future wallet reset support
  final Future<bool> Function(String name) _deleteValue;

  @override
  Future<String?> read() async => (await _readAll())[storageName];

  @override
  Future<void> write(String json) => _setValue(storageName, json);
}

/// Stores the wallet in `<cwd>/network_wallet.json` via an [ExecutionEnv].
///
/// Best effort on permissions: the harness [FileSystem] interface has no
/// chmod, so the file relies on the platform default (0600-class on mobile
/// sandboxes); callers on desktop should treat the file as sensitive.
final class FileWalletBackend implements WalletBackend {
  /// Creates a backend rooted at [env]'s working directory.
  FileWalletBackend(this._env, {this.fileName = 'network_wallet.json'});

  final ExecutionEnv _env;

  /// The wallet file name inside the environment's cwd.
  final String fileName;

  Future<String> get _path async =>
      (await _env.joinPath([_env.cwd, fileName])).getOrThrow();

  @override
  Future<String?> read() async {
    final result = await _env.readTextFile(await _path);
    return switch (result) {
      Ok(:final value) => value,
      Err(:final error) when error.code == FileErrorCode.notFound => null,
      Err(:final error) => throw error,
    };
  }

  @override
  Future<void> write(String json) async {
    final result = await _env.writeFile(await _path, json);
    if (result case Err(:final error)) throw error;
  }
}

/// In-memory backend — for tests and web until an IndexedDB backend lands.
final class MemoryWalletBackend implements WalletBackend {
  /// The stored JSON (null until first write).
  String? stored;

  @override
  Future<String?> read() async => stored;

  @override
  Future<void> write(String json) async => stored = json;
}

/// The device identity keypair.
final class WalletIdentity {
  /// Creates an identity from base64-encoded X25519 keys.
  const WalletIdentity({
    required this.pub,
    required this.priv,
    this.displayName = '',
  });

  /// Base64 X25519 public key (32 bytes decoded).
  final String pub;

  /// Base64 X25519 private key (32 bytes decoded). Never logged.
  final String priv;

  /// Human-readable name shown to other members.
  final String displayName;

  /// Tolerant parse: throws [FormatException] when pub/priv are missing.
  factory WalletIdentity.fromJson(Map<String, Object?> json) {
    final pub = json['pub'];
    final priv = json['priv'];
    if (pub is! String || priv is! String) {
      throw const FormatException('wallet identity missing pub/priv');
    }
    return WalletIdentity(
      pub: pub,
      priv: priv,
      displayName: json['displayName'] is String
          ? json['displayName']! as String
          : '',
    );
  }

  /// Serializes to JSON.
  Map<String, Object?> toJson() => {
    'pub': pub,
    'priv': priv,
    'displayName': displayName,
  };
}

/// X25519 keys for one channel.
final class ChannelKeys {
  /// Creates channel keys from base64-encoded X25519 keys.
  const ChannelKeys({required this.pub, required this.priv});

  /// Base64 X25519 public key.
  final String pub;

  /// Base64 X25519 private key. Never logged.
  final String priv;

  /// Tolerant parse; returns `null` when the entry is malformed.
  static ChannelKeys? tryFromJson(Object? json) {
    if (json is! Map) return null;
    final pub = json['pub'];
    final priv = json['priv'];
    if (pub is! String || priv is! String) return null;
    return ChannelKeys(pub: pub, priv: priv);
  }

  /// Serializes to JSON.
  Map<String, Object?> toJson() => {'pub': pub, 'priv': priv};
}

/// Join metadata for one network.
final class NetworkEntry {
  /// Creates a network entry.
  const NetworkEntry({
    required this.name,
    required this.joinedAt,
    this.memberClass = 'member',
    this.displayName = '',
    this.password,
    this.synced = false,
  });

  /// The network's display name.
  final String name;

  /// ISO-8601 join timestamp.
  final String joinedAt;

  /// Member class: owner|admin|member|guest|agent.
  final String memberClass;

  /// Our display name within this network.
  final String displayName;

  /// The network password, stored so a relaunch can silently re-join
  /// (the contract's sessionToken is memory-only, E7). The wallet is the
  /// device's only secret store, so this lives here and nowhere else.
  final String? password;

  /// Whether the membership came from the signed-in account's server
  /// list ([KeyWallet.syncAccountNetworks]) rather than a local join:
  /// signing out removes account-synced memberships (gh-2131), never
  /// local joins — which carry the re-join credential in [password].
  final bool synced;

  /// A copy of this entry with [synced] set — the merge/rekey helpers
  /// rebuild entries field-wise.
  NetworkEntry withSynced(bool synced) => NetworkEntry(
    name: name,
    joinedAt: joinedAt,
    memberClass: memberClass,
    displayName: displayName,
    password: password,
    synced: synced,
  );

  /// Tolerant parse; returns `null` when the entry is malformed.
  static NetworkEntry? tryFromJson(Object? json) {
    if (json is! Map) return null;
    final name = json['name'];
    if (name is! String) return null;
    return NetworkEntry(
      name: name,
      joinedAt: json['joinedAt'] is String ? json['joinedAt']! as String : '',
      memberClass: json['memberClass'] is String
          ? json['memberClass']! as String
          : 'member',
      displayName: json['displayName'] is String
          ? json['displayName']! as String
          : '',
      password: json['password'] is String ? json['password']! as String : null,
      synced: json['synced'] is bool ? json['synced']! as bool : false,
    );
  }

  /// Serializes to JSON.
  Map<String, Object?> toJson() => {
    'name': name,
    'joinedAt': joinedAt,
    'memberClass': memberClass,
    'displayName': displayName,
    if (password != null) 'password': password,
    if (synced) 'synced': true,
  };
}

/// Where a wallet account's credential comes from (gh-2719): a real
/// in-app OAuth sign-in (the harness owns the token pair and its rotation)
/// or an adopted host session (the host owns the refresh token and the
/// harness holds the access token + expiry only, pulling fresh ones from
/// the host bridge — `HostSessionBridge.freshAccessToken`).
enum WalletAccountSource {
  /// An in-app OAuth sign-in (`google`, `github`, `microsoft`, `apple`).
  oauth,

  /// An adopted host-only-product session (`provider == 'host'`).
  adopted,
}

/// The signed-in ai-native account stored in the wallet (issue #955
/// iteration 3): the OAuth provider, the login (email), the display name,
/// and the token bundle. The access/refresh tokens are device-only
/// exactly like the key material (the I1 invariant extends to them — the
/// wallet is the device's only secret store, and REG-NOLEAK covers the
/// keys; the tokens travel solely as the `Authorization` header they are
/// minted for).
///
/// gh-2719 wallet hygiene: an ADOPTED account (`source: adopted`) carries
/// NO refresh token — the host app owns and rotates it, and the serialized
/// wallet payload must never contain one. Only OAuth accounts carry and
/// persist a refresh token.
final class WalletAccount {
  /// Creates an account entry.
  const WalletAccount({
    required this.provider,
    required this.login,
    required this.displayName,
    required this.accessToken,
    this.refreshToken = '',
    required this.accessExpiresAt,
    this.refreshExpiresAt,
    this.source = WalletAccountSource.oauth,
  });

  /// The OAuth provider (`google`, `github`, `microsoft`, `apple`).
  final String provider;

  /// The account login (the provider email).
  final String login;

  /// The human-readable display name (the wire's `name`).
  final String displayName;

  /// The bearer access token (the ai-native JWT).
  final String accessToken;

  /// The refresh token for `POST /api/auth/refresh`.
  final String refreshToken;

  /// When [accessToken] expires (UTC).
  final DateTime accessExpiresAt;

  /// When [refreshToken] expires (UTC); null = no server-declared limit.
  /// Always null for an adopted account (gh-2719: refresh expiry is the
  /// host's concern).
  final DateTime? refreshExpiresAt;

  /// Where the credential comes from (gh-2719).
  final WalletAccountSource source;

  /// True when this account's credential belongs to the HOST app: an
  /// explicitly-marked adopted account, or any legacy `provider == 'host'`
  /// account persisted before `source` existed (the only producer of that
  /// provider is the adoption path — such a wallet may still carry a
  /// pre-upgrade copied refresh token, which must never be replayed).
  bool get isAdopted =>
      source == WalletAccountSource.adopted || provider == 'host';

  /// Copies this account with a bridge-provided access token (gh-2719):
  /// the adopted-account persistence shape — the new access token + its
  /// expiry, refresh empty, everything else untouched.
  WalletAccount withAccess(String access, {required DateTime expiresAt}) =>
      WalletAccount(
        provider: provider,
        login: login,
        displayName: displayName,
        accessToken: access,
        accessExpiresAt: expiresAt,
        source: source,
      );

  /// Copies this account with the tokens from [tokens] (after a refresh).
  WalletAccount withTokens(TokenBundle tokens) => WalletAccount(
    provider: provider,
    login: login,
    displayName: displayName,
    accessToken: tokens.accessToken,
    refreshToken: tokens.refreshToken,
    accessExpiresAt: tokens.expiresAt,
    refreshExpiresAt: tokens.refreshExpiresAt,
    source: source,
  );

  /// Tolerant parse; returns `null` when the entry is malformed.
  static WalletAccount? tryFromJson(Object? json) {
    if (json is! Map) return null;
    final provider = json['provider'];
    final accessToken = json['accessToken'];
    final refreshToken = json['refreshToken'] is String
        ? json['refreshToken']! as String
        : '';
    final accessExpiresAt = json['accessExpiresAt'] is String
        ? DateTime.tryParse(json['accessExpiresAt']! as String)
        : null;
    if (provider is! String ||
        accessToken is! String ||
        accessExpiresAt == null) {
      return null;
    }
    return WalletAccount(
      provider: provider,
      login: json['login'] is String ? json['login']! as String : '',
      displayName: json['displayName'] is String
          ? json['displayName']! as String
          : '',
      accessToken: accessToken,
      refreshToken: refreshToken,
      accessExpiresAt: accessExpiresAt.toUtc(),
      refreshExpiresAt: json['refreshExpiresAt'] is String
          ? DateTime.tryParse(json['refreshExpiresAt']! as String)?.toUtc()
          : null,
      source: json['source'] == 'adopted'
          ? WalletAccountSource.adopted
          : WalletAccountSource.oauth,
    );
  }

  /// Serializes to JSON (timestamps as ISO-8601 UTC).
  Map<String, Object?> toJson() => {
    'provider': provider,
    'login': login,
    'displayName': displayName,
    'accessToken': accessToken,
    if (refreshToken.isNotEmpty) 'refreshToken': refreshToken,
    'accessExpiresAt': accessExpiresAt.toUtc().toIso8601String(),
    if (refreshExpiresAt case final expiry?)
      'refreshExpiresAt': expiry.toUtc().toIso8601String(),
    if (source == WalletAccountSource.adopted) 'source': 'adopted',
  };
}

/// The device-only fa_network key wallet. Mutations update the in-memory
/// state and, when a [WalletBackend] is attached, persist automatically.
final class KeyWallet {
  KeyWallet._({
    WalletBackend? backend,
    WalletIdentity? identity,
    Map<String, ChannelKeys>? channels,
    Map<String, NetworkEntry>? networks,
    WalletAccount? account,
  })
    // ignore: prefer_initializing_formals
    : _backend = backend,
       // ignore: prefer_initializing_formals
       _identity = identity,
       _channels = Map.of(channels ?? const {}),
       _networks = Map.of(networks ?? const {}),
       // ignore: prefer_initializing_formals
       _account = account;

  WalletBackend? _backend;
  WalletIdentity? _identity;
  final Map<String, ChannelKeys> _channels;
  final Map<String, NetworkEntry> _networks;
  WalletAccount? _account;

  /// Loads the wallet from [backend]. With no stored data, returns an
  /// empty wallet (call [createIfMissing] next). Throws [FormatException]
  /// on corrupted JSON — never silently wipes keys.
  static Future<KeyWallet> load(WalletBackend backend) async {
    final json = await backend.read();
    if (json == null || json.trim().isEmpty) {
      return KeyWallet._(backend: backend);
    }
    final decoded = jsonDecode(json);
    if (decoded is! Map<String, Object?>) {
      throw const FormatException('wallet JSON root is not an object');
    }
    return KeyWallet._(
      backend: backend,
      identity: _parseIdentity(decoded['identity']),
      channels: _parseChannels(decoded['channels']),
      networks: _parseNetworks(decoded['networks']),
      account: WalletAccount.tryFromJson(decoded['account']),
    );
  }

  /// Parses wallet JSON (tolerant: missing optional sections default to
  /// empty; malformed channel/network entries are skipped).
  factory KeyWallet.fromJson(Map<String, Object?> json) => KeyWallet._(
    identity: _parseIdentity(json['identity']),
    channels: _parseChannels(json['channels']),
    networks: _parseNetworks(json['networks']),
    account: WalletAccount.tryFromJson(json['account']),
  );

  /// Parses a wallet JSON string. Throws [FormatException] on garbage.
  static KeyWallet fromJsonString(String jsonString) {
    final decoded = jsonDecode(jsonString);
    if (decoded is! Map<String, Object?>) {
      throw const FormatException('wallet JSON root is not an object');
    }
    return KeyWallet.fromJson(decoded);
  }

  static WalletIdentity? _parseIdentity(Object? json) {
    if (json is! Map<String, Object?>) return null;
    try {
      return WalletIdentity.fromJson(json);
    } on FormatException {
      return null;
    }
  }

  static Map<String, ChannelKeys> _parseChannels(Object? json) {
    if (json is! Map) return {};
    return {
      for (final entry in json.entries)
        if (entry.key is String)
          // ignore: use_null_aware_elements
          if (ChannelKeys.tryFromJson(entry.value) case final keys?)
            entry.key as String: keys,
    };
  }

  static Map<String, NetworkEntry> _parseNetworks(Object? json) {
    if (json is! Map) return {};
    return {
      for (final entry in json.entries)
        if (entry.key is String)
          // ignore: use_null_aware_elements
          if (NetworkEntry.tryFromJson(entry.value) case final network?)
            entry.key as String: network,
    };
  }

  /// Whether an identity keypair exists.
  bool get hasIdentity => _identity != null;

  /// Base64 identity public key, or null before [createIfMissing].
  String? get identityPub => _identity?.pub;

  /// Base64 identity private key (never logged — invariant I2).
  String? get identityPriv => _identity?.priv;

  /// The identity display name.
  String get displayName => _identity?.displayName ?? '';

  /// Unmodifiable view of network metadata, keyed by networkId.
  Map<String, NetworkEntry> get networks => Map.unmodifiable(_networks);

  /// The stored ai-native account (OAuth sign-in), or null.
  WalletAccount? get account => _account;

  /// Serializes the wallet to JSON v1.
  Map<String, Object?> toJson() => {
    'v': 1,
    if (_identity case final identity?) 'identity': identity.toJson(),
    'channels': {
      for (final entry in _channels.entries) entry.key: entry.value.toJson(),
    },
    'networks': {
      for (final entry in _networks.entries) entry.key: entry.value.toJson(),
    },
    if (_account case final account?) 'account': account.toJson(),
  };

  /// The wallet as a JSON string.
  String serialize() => jsonEncode(toJson());

  /// Attaches [backend] and persists the current state to it.
  Future<void> saveTo(WalletBackend backend) {
    _backend = backend;
    return _persist();
  }

  /// Generates the identity keypair when missing (idempotent) and persists.
  Future<void> createIfMissing({String displayName = ''}) async {
    if (_identity != null) return;
    final pair = await EnvelopeCodec.newX25519KeyPair();
    _identity = WalletIdentity(
      pub: pair.pub,
      priv: pair.priv,
      displayName: displayName,
    );
    await _persist();
  }

  /// Records membership of a network and persists.
  Future<void> addNetwork({
    required String networkId,
    required String name,
    String memberClass = 'member',
    String? displayName,
    String? password,
    DateTime? joinedAt,
  }) async {
    _networks[networkId] = NetworkEntry(
      name: name,
      joinedAt: (joinedAt ?? DateTime.now()).toUtc().toIso8601String(),
      memberClass: memberClass,
      displayName: displayName ?? _identity?.displayName ?? '',
      password: password ?? _networks[networkId]?.password,
    );
    await _persist();
  }

  /// Batch-merges account-scoped memberships (`GET /api/networks/mine`)
  /// into the wallet and persists ONCE at the end:
  ///
  /// - a NEW id is inserted in server order with the server's name +
  ///   member class and NO password (the endpoint never returns one —
  ///   the join sheet collects it on first entry);
  /// - a KNOWN id keeps its stored `password`, `joinedAt` and local
  ///   `displayName` (join-time facts the sync cannot know better),
  ///   while the server's network name and member class win;
  /// - local memberships the account list omits (guest joins, other
  ///   accounts) are never removed.
  ///
  /// Returns whether anything changed (callers skip persistence work and
  /// notifications on a no-op merge).
  Future<bool> syncAccountNetworks(
    Iterable<AccountNetworkInfo> networks,
  ) async {
    var changed = false;
    for (final network in networks) {
      var existing = _networks[network.id];
      // Pre-contract wallets keyed memberships by network NAME. When the
      // account list names that same network, migrate the legacy row
      // (password + channel keys) to the canonical id instead of leaving
      // a second, passwordless duplicate behind.
      if (existing == null &&
          network.id != network.name &&
          _networks[network.name]?.name == network.name) {
        changed = _rekeyNetworkInMemory(from: network.name, to: network.id);
        existing = _networks[network.id];
      }
      if (existing == null) {
        _networks[network.id] = NetworkEntry(
          name: network.name,
          joinedAt: DateTime.now().toUtc().toIso8601String(),
          memberClass: network.memberClass.name,
          displayName: _identity?.displayName ?? '',
          synced: true,
        );
        changed = true;
      } else if (existing.name != network.name ||
          existing.memberClass != network.memberClass.name) {
        _networks[network.id] = NetworkEntry(
          name: network.name,
          joinedAt: existing.joinedAt,
          memberClass: network.memberClass.name,
          displayName: existing.displayName,
          password: existing.password,
          // A local join the account also lists stays LOCAL (it carries
          // the re-join credential); only a passwordless row is
          // account-owned, and the sync now pins that on the flag.
          synced: existing.password == null ? true : existing.synced,
        );
        changed = true;
      }
    }
    if (changed) await _persist();
    return changed;
  }

  /// Re-keys a membership (and its `<networkId>/<channel>` channel keys)
  /// from [from] to [to] and persists. Returns whether anything moved.
  /// A no-op when [from] is absent or equals [to].
  Future<bool> rekeyNetwork({required String from, required String to}) async {
    final changed = _rekeyNetworkInMemory(from: from, to: to);
    if (changed) await _persist();
    return changed;
  }

  /// The in-memory half of [rekeyNetwork] — moves the membership and its
  /// channel-key prefix without touching the backend, so batch merges can
  /// fold any number of migrations into ONE persist.
  bool _rekeyNetworkInMemory({required String from, required String to}) {
    if (from == to) return false;
    final legacy = _networks.remove(from);
    if (legacy == null) return false;
    final target = _networks[to];
    _networks[to] = target == null
        ? legacy
        : NetworkEntry(
            name: target.name,
            joinedAt: target.joinedAt,
            memberClass: target.memberClass,
            displayName: target.displayName,
            password: target.password ?? legacy.password,
            synced: target.synced || legacy.synced,
          );
    final prefix = '$from/';
    final legacyChannelEntries = {
      for (final key in _channels.keys.where((k) => k.startsWith(prefix)))
        key.substring(prefix.length): _channels[key]!,
    };
    for (final entry in legacyChannelEntries.entries) {
      _channels.putIfAbsent('$to/${entry.key}', () => entry.value);
    }
    _channels.removeWhere((key, _) => key.startsWith(prefix));
    return true;
  }

  /// Stores channel keys under `<networkId>/<channel>` and persists.
  Future<void> addChannelKeys({
    required String networkId,
    required String channel,
    required String pub,
    required String priv,
  }) async {
    _channels['$networkId/$channel'] = ChannelKeys(pub: pub, priv: priv);
    await _persist();
  }

  /// Stores the ai-native account (provider sign-in) and persists.
  Future<void> saveAccount(WalletAccount account) async {
    _account = account;
    await _persist();
  }

  /// Drops the stored ai-native account (sign-out) and persists.
  ///
  /// The account-synced memberships go with it (gh-2131: after sign-out
  /// the networks list kept showing the signed-in account's networks).
  /// "Account-synced" is the persisted [NetworkEntry.synced] flag —
  /// pinned by [KeyWallet.syncAccountNetworks] on insert/update — not a
  /// password-shape convention: a membership row the account sync never
  /// touched (a legacy passwordless local entry) survives sign-out.
  /// Local joins (and their channel keys, the re-join credentials)
  /// always survive.
  Future<void> clearAccount() async {
    if (_account == null) return;
    _account = null;
    final synced = _networks.entries
        .where((e) => e.value.synced)
        .map((e) => e.key)
        .toList();
    for (final id in synced) {
      _networks.remove(id);
      _channels.removeWhere((key, _) => key.startsWith('$id/'));
    }
    await _persist();
  }

  /// Removes a network and all of its channel keys, then persists.
  Future<void> removeNetwork(String networkId) async {
    _networks.remove(networkId);
    _channels.removeWhere((key, _) => key.startsWith('$networkId/'));
    await _persist();
  }

  /// Replaces the whole contents with [other]'s and persists (wallet
  /// import): the live wallet object stays in place, so every holder
  /// (session manager, UI) sees the imported identity/keys/memberships
  /// without a restart.
  Future<void> replaceWith(KeyWallet other) async {
    _identity = other._identity;
    _channels
      ..clear()
      ..addAll(other._channels);
    _networks
      ..clear()
      ..addAll(other._networks);
    _account = other._account;
    await _persist();
  }

  /// The stored keys for `<networkId>/<channel>`, or null.
  PubPriv? channelKeysFor(String networkId, String channel) {
    final keys = _channels['$networkId/$channel'];
    return keys == null ? null : (pub: keys.pub, priv: keys.priv);
  }

  /// The identity as a cryptography [SimpleKeyPair].
  Future<SimpleKeyPair> identityKeyPair() async {
    final identity = _identity;
    if (identity == null) {
      throw StateError('wallet has no identity; call createIfMissing first');
    }
    return const EnvelopeCodec().keyPairFromPriv(identity.priv);
  }

  /// The channel keys for `<networkId>/<channel>` as a [SimpleKeyPair].
  Future<SimpleKeyPair> channelKeyPair(String networkId, String channel) async {
    final keys = _channels['$networkId/$channel'];
    if (keys == null) {
      throw StateError('no channel keys for $networkId/$channel');
    }
    return const EnvelopeCodec().keyPairFromPriv(keys.priv);
  }

  Future<void> _persist() async {
    final backend = _backend;
    if (backend != null) await backend.write(serialize());
  }
}
