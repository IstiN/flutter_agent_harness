/// AIIN (aiin.by) provider command handling: the `/provider aiin` connect
/// flow (browser sign-in + automatic API-key registration) and the manual
/// `sk-aiin-…` key path.
///
/// Split out of `provider_commands.dart` to keep that file under the repo's
/// 2800-line size gate. A facade library importing `agent_cli.dart`, so the
/// extension reaches the class's public/@internal surface with no other
/// change.
///
/// Deliberately decomposed into small helpers (CC ≤ 3) — the repo's CRAP
/// ratchet rejects methods whose untested cyclomatic complexity exceeds the
/// pinned threshold.
library;

import 'dart:async';

import 'package:meta/meta.dart';

import '../model_roles/provider_catalog.dart';
import '../providers/aiin_auth.dart';

import 'aiin_connect_server.dart';
import 'custom_providers.dart';
import 'openrouter_oauth_server.dart';
import 'provider_flow.dart';

import 'agent_cli.dart';

typedef StringStringPair = (String, String?);

/// The aiin provider CLI commands (naming only: a private extension is
/// library-private and cannot cross the partless boundary).
extension AgentCliAinCommands on AgentCli {
  /// Dispatches `/provider aiin [--no-browser] [key [apiKey]]`:
  ///
  /// - `/provider aiin` — browser sign-in (OAuth proxy flow) + key
  ///   registration;
  /// - `/provider aiin --no-browser` — the same, without the automatic
  ///   browser launch (the URL prints prominently instead; gh-1450);
  /// - `/provider aiin key [apiKey]` — paste an existing `sk-aiin-…` key.
  ///
  /// Returns true when the command targeted AIIN.
  /// Internal: shared across the agent_cli facade files.
  @internal
  bool startAiinArg(List<String> args) {
    if (args.first != 'aiin') return false;
    if (args.length == 1) {
      unawaited(handleAiinConnectCommand());
      return true;
    }
    if (args.length == 2 && args[1] == '--no-browser') {
      unawaited(handleAiinConnectCommand(noBrowser: true));
      return true;
    }
    return args[1] == 'key' ? _startAiinKeyArg(args) : _aiinUsage();
  }

  /// `/provider aiin key [apiKey]` — true when the argument shape is valid.
  bool _startAiinKeyArg(List<String> args) {
    if (args.length > 3) return _aiinUsage();
    unawaited(
      handleAiinConnectCommand(pasteKey: args.length > 2 ? args[2] : null),
    );
    return true;
  }

  /// Prints the command usage. Always "handled" (true).
  bool _aiinUsage() {
    io.writeln('usage: /provider aiin [--no-browser] [key [apiKey]]');
    return true;
  }

  /// The AIIN connect flow: sign-in method choice (browser or pasted key),
  /// the connect itself, then the shared model-pick + named-entry apply.
  /// [noBrowser] skips the connect flow's automatic browser launch — the
  /// URL prints prominently instead (gh-1450).
  Future<void> handleAiinConnectCommand({
    String? pasteKey,
    bool noBrowser = false,
  }) async {
    if (providerFlowActive) return;
    providerFlowActive = true;
    try {
      final credential = await _aiinAcquireCredential(
        pasteKey: pasteKey,
        noBrowser: noBrowser,
      );
      if (credential != null) {
        final (credentialKey, credentialEmail) = credential;
        await _applyAiinCredentials(credentialKey, email: credentialEmail);
      }
    } finally {
      providerFlowActive = false;
      promptLineBuffer.clear();
    }
  }

  /// Resolves the `sk-aiin-…` credential: the pasted [pasteKey], a key the
  /// user typed in, or the browser connect flow. Null = cancelled.
  Future<StringStringPair?> _aiinAcquireCredential({
    String? pasteKey,
    bool noBrowser = false,
  }) async {
    if (pasteKey != null) return (pasteKey, null);
    final choice = await pickOption('AIIN (aiin.by) sign-in', [
      (
        'browser',
        'Sign in with the browser',
        'register a new sk-aiin API key automatically',
      ),
      (
        'key',
        'Paste an existing API key',
        'for keys created in the AIIN cabinet',
      ),
    ], initialKey: 'browser');
    if (choice == null) {
      io.writeln('AIIN setup cancelled');
      return null;
    }
    return choice == 'key'
        ? _aiinAcquirePastedKey()
        : _aiinConnectViaBrowser(noBrowser: noBrowser);
  }

  /// Asks for an existing key. Null = cancelled / empty answer.
  Future<StringStringPair?> _aiinAcquirePastedKey() async {
    final answer = await askLine('AIIN API key (sk-aiin-…): ', secret: true);
    final trimmed = answer?.trim() ?? '';
    if (trimmed.isEmpty) {
      io.writeln('AIIN setup cancelled');
      return null;
    }
    return (trimmed, null);
  }

  /// The browser connect: identity-provider pick, then the loopback OAuth
  /// proxy flow. Null = cancelled at either step. [noBrowser] skips the
  /// automatic browser launch (gh-1450).
  Future<StringStringPair?> _aiinConnectViaBrowser({
    bool noBrowser = false,
  }) async {
    final provider = await _pickAiinIdentityProvider();
    if (provider == null) {
      io.writeln('AIIN setup cancelled');
      return null;
    }
    final result = await _runAiinConnect(provider, noBrowser: noBrowser);
    if (result == null) {
      io.writeln('AIIN setup cancelled');
      return null;
    }
    io.writeln(
      'AIIN API key registered (${result.apiKey.prefix}…) — stored in '
      'the secure store; manage keys in the AIIN cabinet',
    );
    return (result.apiKey.raw, result.email);
  }

  /// Runs the connect flow, honoring the test seam.
  Future<AiinConnectResult?> _runAiinConnect(
    String provider, {
    bool noBrowser = false,
  }) {
    final connectFn = config.aiinConnectFn;
    if (connectFn != null) {
      return connectFn(provider: provider, onStatus: io.writeln);
    }
    return runAiinConnectCliFlow(
      onStatus: io.writeln,
      shouldOpenBrowserFn: () => shouldLaunchBrowser(noBrowserFlag: noBrowser),
      // gh-2466: the provider this flow already asked for rides the hosted
      // login URL as a hint — the page preselects it and skips its own
      // picker (one selection per sign-in).
      provider: provider,
      // The configured HTTP client (faked in tests) carries the exchange
      // and key-registration calls; only the loopback callback is a real
      // socket.
      client: modelFetchClient('aiin'),
    );
  }

  /// Fetches the live identity-provider list (google first, matching the
  /// AIIN cabinet's default) and lets the user pick. Falls back to google
  /// when the list cannot be fetched (offline / standalone mode).
  Future<String?> _pickAiinIdentityProvider() async {
    var providers = await fetchAiinOAuthProviders(
      client: modelFetchClient('aiin'),
    ).catchError((_) => const <String>[]);
    if (providers.isEmpty) providers = const [aiinDefaultOAuthProvider];
    providers = [
      aiinDefaultOAuthProvider,
      ...providers.where((p) => p != aiinDefaultOAuthProvider),
    ];
    return pickOption('AIIN sign-in provider', [
      for (final p in providers) (p, p, 'account sign-in via aiin.by'),
    ]);
  }

  /// Applies a connected AIIN credential: model pick from the live
  /// endpoint, a named registry entry (the account email, so several AIIN
  /// accounts coexist), secure-store persistence, and the provider switch.
  Future<void> _applyAiinCredentials(String key, {String? email}) async {
    final spec = providerCatalog['aiin']!;
    final url = spec.defaultBaseUrl;
    final registry = config.customProviders;
    final name = await _aiinEntryName(registry, url, email);
    final picked = await _aiinPickModel(url, key);
    if (picked == null) {
      io.writeln('AIIN setup cancelled');
      return;
    }
    await applyCustomProviderSetup(
      CustomProviderSetup(
        spec: spec,
        baseUrl: url,
        name: name,
        modelId: picked,
        token: key,
      ),
    );
  }

  /// Resolves the registry entry name: an existing entry on the same
  /// endpoint keeps its name; otherwise the account email (or the derived
  /// default), confirmed through the shared name prompt.
  Future<String> _aiinEntryName(
    CustomProviderRegistry? registry,
    String url,
    String? email,
  ) async {
    final existing = registry != null ? entryForBaseUrl(registry, url) : null;
    final defaultName = existing?.name ?? registry?.deriveName(url) ?? 'aiin';
    if (registry == null) return defaultName;
    // The signed-in account's email IS the natural entry name — several
    // AIIN accounts coexist. Re-logins to the same account keep the name.
    return await askConnectProviderName(
          email ?? defaultName,
          sameBaseUrl: url,
        ) ??
        defaultName;
  }

  /// The AIIN model step: live `/v1/models` (public on api.aiin.by) with a
  /// manual-entry fallback. Null = cancelled.
  Future<String?> _aiinPickModel(String url, String key) async {
    final ids = await fetchProviderModelIds('aiin', url, key);
    if (ids.isNotEmpty) return pickModelFromList(ids, title: 'AIIN model');
    final manual = await askLine('AIIN model id: ');
    final trimmed = manual?.trim() ?? '';
    return trimmed.isEmpty ? null : trimmed;
  }
}
