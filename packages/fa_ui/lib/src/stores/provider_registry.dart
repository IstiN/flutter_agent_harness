// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';

import 'package:fa_ui/src/stores/keychain_store.dart';
import 'package:fa_ui/src/stores/session_keys_store.dart';

/// Provenance of a registry entry (issue #327 AC4): [localProviderProvenance]
/// for entries added on this surface (panel edit, preset connect, SSO flow);
/// anything else is a synced seed (`synced-from-cli@<host>` — the
/// extension's faProviders wording). The providers panel renders the matching
/// `[local]`/`[synced]` badge so a partition holding only synced (or only
/// local) rows is visible, not silent.
const localProviderProvenance = 'local';

/// Provenance of the host-session entry (issue #2391): upserted by the
/// boot resolver from the product profile, single source of truth — the
/// profile — and read-only on the Providers screen (`[host]` badge, no
/// key/reconnect/delete).
const hostProviderProvenance = 'host';

/// A user-added OpenAI-compatible provider definition.
///
/// Definitions are non-secret (name, endpoint, default model) and are
/// persisted by [ProviderRegistry]; the API key is NOT part of the
/// definition — the live key rides [ProviderRegistry.rememberKey] and its
/// persistent backends, never this non-secret JSON.
final class CustomProvider {
  const CustomProvider({
    required this.id,
    required this.name,
    required this.baseUrl,
    required this.modelId,
    this.requiresKey = false,
    this.provenance = localProviderProvenance,
    this.kind,
  });

  /// Restores a definition from its JSON form (see [toJson]). Entries
  /// persisted before provenance existed read as [localProviderProvenance].
  factory CustomProvider.fromJson(Map<String, dynamic> json) => CustomProvider(
    id: json['id'] as String,
    name: json['name'] as String,
    baseUrl: json['baseUrl'] as String,
    modelId: json['modelId'] as String,
    requiresKey: json['requiresKey'] == true,
    provenance: (json['provenance'] as String?) ?? localProviderProvenance,
    kind: json['kind'] as String?,
  );

  /// Stable unique id (assigned by the registry at add time).
  final String id;

  /// Display name shown in the provider picker.
  final String name;

  /// OpenAI-compatible chat-completions endpoint.
  final String baseUrl;

  /// Default model id, prefilled when the provider is selected.
  final String modelId;

  /// Whether a key was ever remembered for this entry (issue #329): the
  /// non-secret marker letting the keyless-request guard tell "keyless by
  /// design" (Ollama/llama.cpp, never had a key) from "keyed entry whose
  /// key does not resolve on this surface" (secure store lost/broken) —
  /// the latter must fail with a named message, never a raw provider 401.
  final bool requiresKey;

  /// Where this entry came from: [localProviderProvenance] or a synced
  /// seed (`synced-from-cli@<host>`). Drives the panel's provenance badge.
  final String provenance;

  /// The entry's provider identity, saved by the connect flow that created
  /// it (`chatgpt-codex`, `copilot`, `dial`, `aiin`) — the model-list
  /// dispatch's identity hint beats URL-shape matching, so a codex entry
  /// whose URL was later edited/proxied stays on the codex wire. Null for
  /// plain OpenAI-shaped entries (URL matching is the only signal there).
  final String? kind;

  /// JSON form persisted in the registry file.
  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'baseUrl': baseUrl,
    'modelId': modelId,
    if (requiresKey) 'requiresKey': true,
    'provenance': provenance,
    if (kind != null) 'kind': kind,
  };

  /// Identity is the [id], so edited copies match dropdown selections made
  /// from earlier instances.
  @override
  bool operator ==(Object other) => other is CustomProvider && other.id == id;

  @override
  int get hashCode => id.hashCode;

  @override
  String toString() => 'CustomProvider($id, $name)';
}

/// The user-added providers shown alongside the built-in presets in the
/// settings form's provider picker.
///
/// Definitions persist as JSON at `providers.json` in the root of the
/// sandbox filesystem ([ExecutionEnv.cwd]) — on web that file rides the
/// IndexedDB snapshot of the persistent env, on IO it is a plain file in the
/// sandbox/app-documents directory; the env abstraction makes both the same
/// code path. Secret values never enter this JSON: [rememberKey] keeps the
/// live value in process memory, while boot hydration restores it from the
/// Keychain or the portable [SessionKeysStore] fallback used on web.
class ProviderRegistry extends ChangeNotifier {
  ProviderRegistry._(this._env, [this._keychain, this._sessionKeysStore]);

  /// A registry without persistence (tests, widget fallbacks): mutations
  /// notify listeners but nothing is written anywhere.
  ProviderRegistry.inMemory()
    : _env = null,
      _keychain = null,
      _sessionKeysStore = null;

  /// File name (under [ExecutionEnv.cwd]) the registry persists to.
  static const fileName = 'providers.json';

  /// Schema version of the JSON envelope; other versions load as empty.
  static const _version = 1;

  final ExecutionEnv? _env;

  /// The iOS/macOS Keychain backend (see [KeychainStore]); when available,
  /// provider keys persist there (host-scoped names, same convention as the
  /// CLI's `FA_KEY_<HOST>`) instead of staying session-only.
  final KeychainStore? _keychain;
  var _useKeychain = false;

  /// The saved-keys store: the portable fallback backend connect flows
  /// use when no Keychain is available (the ONLY persistent key backend on
  /// web). Boot hydration and [storedKeyFor] read it; explicit connect
  /// flows own the writes.
  final SessionKeysStore? _sessionKeysStore;
  final List<CustomProvider> _providers = [];
  final Map<String, String> _sessionKeys = {};

  /// User-chosen default models for the built-in hosted presets, keyed by
  /// the preset's name string (`'openrouter'`, …) — the registry is a
  /// service and must not import the UI layer where the preset enum lives.
  /// Persisted next to `providers` in the same envelope.
  final Map<String, String> _presetModels = {};

  /// The secure-store key name backing [baseUrl]'s key:
  /// `FA_KEY_API_ACME_COM`, `FA_KEY_LOCALHOST_11434`.
  static String keyNameFor(String baseUrl) =>
      // The single canonical algorithm lives in the harness
      // (CustomProviderRegistry.keyNameFor) — the CLI and the app produce
      // identical FA_KEY_<HOST> names for the same endpoint.
      CustomProviderRegistry.keyNameFor(baseUrl);

  /// Loads the registry persisted in [env]; a missing, unreadable, or
  /// corrupt file yields an empty registry (never crashes boot). With a
  /// working [keychain], per-provider keys are read from it (session-only
  /// memory otherwise).
  static Future<ProviderRegistry> load(
    ExecutionEnv env, {
    KeychainStore? keychain,
    SessionKeysStore? sessionKeys,
  }) async {
    final registry = ProviderRegistry._(env, keychain, sessionKeys);
    await registry._load();
    return registry;
  }

  /// The persisted providers, in insertion order.
  List<CustomProvider> get providers => List.unmodifiable(_providers);

  /// The first entry named [name] (case-insensitive), or null — the CLI
  /// `CustomProviderRegistry.find` convention: a name is an entry's
  /// identity, and name lookups fold case (issue #977).
  CustomProvider? byName(String name) {
    final lower = name.trim().toLowerCase();
    for (final provider in _providers) {
      if (provider.name.toLowerCase() == lower) return provider;
    }
    return null;
  }

  /// The first entry serving [baseUrl], or null — the CLI
  /// `_entryForBaseUrl` convention: base-URL lookups survive renames, so a
  /// re-connect finds a renamed entry instead of duplicating it (issue
  /// #977).
  CustomProvider? byBaseUrl(String baseUrl) {
    for (final provider in _providers) {
      if (provider.baseUrl == baseUrl) return provider;
    }
    return null;
  }

  /// The session-only API key remembered for provider [id], if any.
  String? keyFor(String id) => _sessionKeys[id];

  /// The session key whose secure-store name is [keyName] (see
  /// [keyNameFor]): the remembered key of the first provider whose endpoint
  /// maps to that name. Lets named-key consumers (media slot `apiKeyName`
  /// references) reach custom-provider session keys.
  String? keyValueForName(String keyName) {
    for (final provider in _providers) {
      if (ProviderRegistry.keyNameFor(provider.baseUrl) == keyName) {
        final key = _sessionKeys[provider.id];
        if (key != null && key.isNotEmpty) return key;
      }
    }
    return null;
  }

  /// The credential the secure store keeps for provider [id] (gh-2597):
  /// the same slots the boot hydration resolves ([_secureKeyFor] — the
  /// host-scoped `FA_KEY_<HOST>` entry, the entry-scoped Copilot slot as
  /// the fallback), read FRESH so a mid-session store change is visible.
  /// Strictly read-only (a session-bridged key stays a session key, E4)
  /// and degrading to `''` on ANY store error (Keychain locked, E10) —
  /// the caller reports `no-credential`, the settings screen never
  /// crashes. The empty string for an unknown [id] or a registry without
  /// a secure backend (the in-memory instance).
  Future<String> storedKeyFor(String id) async {
    final provider = _providers.where((p) => p.id == id).firstOrNull;
    if (provider == null) return '';
    try {
      final secure = _savedKeysSnapshot();
      final keychain = _keychain;
      if (keychain != null) secure.addAll(await keychain.readAll());
      return _secureKeyFor(secure, provider) ?? '';
    } on Object {
      return '';
    }
  }

  /// The user-chosen default model for the preset named [presetKey]
  /// (`'openrouter'`, …), if one was saved; null means "use the preset's
  /// built-in default".
  String? presetModelOverride(String presetKey) => _presetModels[presetKey];

  /// Saves [modelId] as the default model of the preset named [presetKey];
  /// null/empty clears the override (the preset's built-in default applies
  /// again). Persists and notifies.
  Future<void> setPresetModelOverride(String presetKey, String? modelId) async {
    final trimmed = modelId?.trim() ?? '';
    if (trimmed.isEmpty) {
      if (_presetModels.remove(presetKey) == null) return;
    } else {
      if (_presetModels[presetKey] == trimmed) return;
      _presetModels[presetKey] = trimmed;
    }
    await _save();
    notifyListeners();
  }

  /// Remembers [key] for provider [id]; an empty key forgets the entry.
  /// With a secure backend the key persists there (host-scoped name);
  /// otherwise it stays session-only — a state the UI must state plainly
  /// (issue #329), never one discovered via a 401 after a restart.
  /// Either way the entry's [CustomProvider.requiresKey] marker flips with
  /// the key so the keyless-request guard can name an entry whose key is
  /// gone. Notifies listeners so key-aware UI (the settings Keys section)
  /// refreshes.
  void rememberKey(String id, String key) {
    if (key.isEmpty) {
      _sessionKeys.remove(id);
    } else {
      _sessionKeys[id] = key;
    }
    final index = _providers.indexWhere((p) => p.id == id);
    if (index >= 0) {
      final provider = _providers[index];
      if (provider.requiresKey != key.isNotEmpty) {
        _providers[index] = CustomProvider(
          id: provider.id,
          name: provider.name,
          baseUrl: provider.baseUrl,
          modelId: provider.modelId,
          provenance: provider.provenance,
          requiresKey: key.isNotEmpty,
          kind: provider.kind,
        );
        // The marker rides providers.json — persist the flip (best
        // effort, fire-and-forget like every save).
        _save();
      }
      final keychain = _keychain;
      if (_useKeychain && keychain != null) {
        // Fire and forget: persistence must never block the form.
        final name = keyNameFor(provider.baseUrl);
        if (key.isEmpty) {
          keychain.delete(name);
        } else {
          keychain.set(name, key);
        }
      }
    }
    notifyListeners();
  }

  /// Adds a provider and returns it (with its assigned [CustomProvider.id]).
  /// With a secure backend an already-stored key for this endpoint is
  /// picked up immediately (re-created providers keep their key — and are
  /// marked keyed, issue #329).
  Future<CustomProvider> add({
    required String name,
    required String baseUrl,
    required String modelId,
    String? kind,
  }) async {
    var remembered = '';
    if (_useKeychain) {
      final secure = await _keychain?.readAll();
      remembered = secure?[keyNameFor(baseUrl)] ?? '';
    }
    final provider = CustomProvider(
      id: 'p${DateTime.now().microsecondsSinceEpoch}',
      name: name,
      baseUrl: baseUrl,
      modelId: modelId,
      requiresKey: remembered.isNotEmpty,
      kind: kind,
    );
    _providers.add(provider);
    if (remembered.isNotEmpty) {
      _sessionKeys[provider.id] = remembered;
    }
    await _save();
    notifyListeners();
    return provider;
  }

  /// Replaces the provider with [updated]'s id (matched by id, so the new
  /// instance keeps dropdown selections valid).
  Future<void> update(CustomProvider updated) async {
    final index = _providers.indexWhere((p) => p.id == updated.id);
    if (index < 0) return;
    _providers[index] = updated;
    await _save();
    notifyListeners();
  }

  /// Appends [entry], or replaces the existing entry with the same id in
  /// place (insertion order preserved) — the boot-time seam for entries
  /// whose id is fixed by contract (the host-session `host` row, issue
  /// #2391). Persists and notifies. Content (not the id-only [==-based]
  /// equality) decides whether a write happens at all.
  Future<CustomProvider> upsert(CustomProvider entry) async {
    final index = _providers.indexWhere((p) => p.id == entry.id);
    if (index >= 0) {
      final existing = _providers[index];
      final same =
          existing.name == entry.name &&
          existing.baseUrl == entry.baseUrl &&
          existing.modelId == entry.modelId &&
          existing.provenance == entry.provenance &&
          existing.kind == entry.kind &&
          existing.requiresKey == entry.requiresKey;
      if (same) return existing;
      _providers[index] = entry;
    } else {
      _providers.add(entry);
    }
    await _save();
    notifyListeners();
    return entry;
  }

  /// Remembers [key] for provider [id] in PROCESS MEMORY ONLY — the
  /// host-session bridge's invariant (issue #2391): the bridged key is
  /// never written to providers.json, never flipped onto the entry's
  /// requiresKey marker, and never persisted to any secure store. A reload
  /// re-reads it from the bridge. An empty key forgets the entry.
  void rememberSessionKey(String id, String key) {
    if (key.isEmpty) {
      _sessionKeys.remove(id);
    } else {
      _sessionKeys[id] = key;
    }
    notifyListeners();
  }

  /// Removes the provider with [id] and every canonical key slot (Keychain
  /// and the saved-keys fallback, host- and entry-scoped). A Copilot entry's
  /// GitHub token also has its dedicated entry-scoped
  /// (`FA_KEY_COPILOT_<NAME>`, the CLI contract) — that slot is removed
  /// from the Keychain AND the saved-keys store (the connect flow's
  /// Keychain-first/saved-keys-fallback write). Every delete call degrades
  /// gracefully (see [KeychainStore.delete]/[SessionKeysStore.delete]), so
  /// a failed secure-store delete never aborts the registry save.
  Future<void> remove(String id) async {
    final removed = _providers.where((p) => p.id == id).firstOrNull;
    _providers.removeWhere((p) => p.id == id);
    _sessionKeys.remove(id);
    if (removed != null) {
      final keyNames = CustomProviderRegistry.keySlotCandidates(
        removed.baseUrl,
        providerName: removed.name,
      );
      if (_useKeychain) {
        for (final name in keyNames) {
          await _keychain?.delete(name);
        }
      }
      for (final name in keyNames) {
        await _sessionKeysStore?.delete(name);
      }
      if (isCopilotBaseUrl(removed.baseUrl)) {
        final entryKey = CustomProviderRegistry.copilotEntryKeyName(
          removed.name,
        );
        if (_useKeychain) await _keychain?.delete(entryKey);
        await _sessionKeysStore?.delete(entryKey);
      }
    }
    await _save();
    notifyListeners();
  }

  Future<void> _load() async {
    await _loadPersisted();
    await _hydrateKeys();
  }

  /// Reads and applies `providers.json`; a missing, unreadable, or corrupt
  /// file is ignored (the registry stays as-is, never crashes boot).
  Future<void> _loadPersisted() async {
    final env = _env;
    if (env == null) return;
    try {
      final text = (await env.readTextFile('${env.cwd}/$fileName')).valueOrNull;
      if (text != null) _applyPersisted(text);
    } on Object {
      // Corrupt or incompatible file → empty registry, never crash boot.
    }
  }

  /// Decodes [text] into the provider list and preset-model overrides; an
  /// envelope with the wrong version or shape applies nothing.
  void _applyPersisted(String text) {
    final decoded = jsonDecode(text);
    if (decoded is! Map<String, dynamic> ||
        decoded['version'] != _version ||
        decoded['providers'] is! List) {
      return;
    }
    _providers
      ..clear()
      ..addAll([
        for (final entry in decoded['providers'] as List)
          CustomProvider.fromJson((entry as Map).cast<String, dynamic>()),
      ]);
    _applyPresetModels(decoded['presetModels']);
  }

  /// Applies the persisted preset-model overrides: unknown/absent keys
  /// load as empty; non-string values are ignored (a hand-edited file must
  /// not crash boot).
  void _applyPresetModels(Object? raw) {
    if (raw is! Map) return;
    _presetModels
      ..clear()
      ..addAll({
        for (final entry in raw.entries)
          if (_validPresetModelEntry(entry))
            entry.key as String: entry.value as String,
      });
  }

  /// A preset-model override persists only as `String: non-empty String`.
  static bool _validPresetModelEntry(MapEntry<Object?, Object?> entry) =>
      entry.key is String &&
      entry.value is String &&
      (entry.value as String).isNotEmpty;

  /// Hydrates per-provider keys from the saved-keys fallback and Keychain.
  /// Web has no Keychain: `session_keys.json` is the persistent backend
  /// there, so returning early on a missing Keychain loses every saved
  /// custom-provider key at restart. Keychain values win on conflict.
  Future<void> _hydrateKeys() async {
    final secure = _savedKeysSnapshot();
    final keychain = _keychain;
    if (keychain != null && await keychain.isAvailable()) {
      _useKeychain = true;
      secure.addAll(await keychain.readAll());
    }
    if (_hydrateProviderKeys(secure)) await _save();
  }

  /// A value snapshot of the portable saved-keys backend (never logged).
  Map<String, String> _savedKeysSnapshot() {
    final store = _sessionKeysStore;
    if (store == null) return <String, String>{};
    final values = <String, String>{};
    for (final name in store.names) {
      final value = store.valueOf(name);
      if (value != null && value.isNotEmpty) values[name] = value;
    }
    return values;
  }

  /// Hydrates every provider's key from [secure]; returns true when a
  /// requiresKey marker was upgraded — the flip persists HERE, waiting for
  /// the next save would redo the upgrade on every boot (issue #329).
  bool _hydrateProviderKeys(Map<String, String> secure) {
    var markerUpgraded = false;
    for (var i = 0; i < _providers.length; i++) {
      if (_hydrateProviderKey(secure, i)) markerUpgraded = true;
    }
    return markerUpgraded;
  }

  /// Hydrates provider [i]'s key from [secure]; returns true when the
  /// entry was upgraded to a keyed one.
  bool _hydrateProviderKey(Map<String, String> secure, int i) {
    final provider = _providers[i];
    final value = _secureKeyFor(secure, provider);
    if (value == null || value.isEmpty) return false;
    _sessionKeys[provider.id] = value;
    if (!provider.requiresKey) {
      _providers[i] = CustomProvider(
        id: provider.id,
        name: provider.name,
        baseUrl: provider.baseUrl,
        modelId: provider.modelId,
        provenance: provider.provenance,
        requiresKey: true,
        kind: provider.kind,
      );
      return true;
    }
    return false;
  }

  /// The secure-store key for [provider]. Connect flows may persist an
  /// entry-scoped slot (several accounts on one endpoint), while older and
  /// manual flows use the host-scoped slot. Probe the SAME canonical
  /// candidates as the CLI or an AIIN key is present but invisible after
  /// restart. Copilot additionally has its own entry-scoped contract.
  String? _secureKeyFor(Map<String, String> secure, CustomProvider provider) {
    for (final name in CustomProviderRegistry.keySlotCandidates(
      provider.baseUrl,
      providerName: provider.name,
    )) {
      final value = secure[name];
      if (value != null && value.isNotEmpty) return value;
    }
    return _copilotEntryKey(secure, provider);
  }

  /// Copilot entries persist the GitHub token ENTRY-scoped
  /// (`FA_KEY_COPILOT_<NAME>`, the connect flow / CLI contract), never
  /// host-scoped — hydrate from that slot or a restart loses the key and
  /// every model fetch silently 401s.
  String? _copilotEntryKey(
    Map<String, String> secure,
    CustomProvider provider,
  ) {
    if (!isCopilotBaseUrl(provider.baseUrl)) return null;
    final scoped =
        secure[CustomProviderRegistry.copilotEntryKeyName(provider.name)];
    if (scoped == null || scoped.isEmpty) return null;
    return scoped;
  }

  Future<void> _save() async {
    final env = _env;
    if (env == null) return;
    try {
      await env.writeFile(
        '${env.cwd}/$fileName',
        jsonEncode({
          'version': _version,
          'providers': [for (final p in _providers) p.toJson()],
          if (_presetModels.isNotEmpty) 'presetModels': _presetModels,
        }),
      );
    } on Object {
      // Best effort: a failed write must not break the settings UI.
    }
  }
}
