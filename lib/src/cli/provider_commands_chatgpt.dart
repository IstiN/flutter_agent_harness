/// The ChatGPT/Codex provider branch of `/provider`: the PKCE OAuth flow
/// (Codex CLI client id), the headless OAuth variant, and the model pick.
/// A facade library importing `agent_cli.dart`, so the extension reaches
/// the class's public/@internal surface with no other change.
library;

import 'dart:async';

import 'package:meta/meta.dart';

import '../model_roles/provider_catalog.dart';
import '../providers/chatgpt_codex_models.dart';
import '../providers/chatgpt_oauth.dart';

import 'chatgpt_oauth_server.dart';
import 'custom_providers.dart';
import 'openrouter_oauth_server.dart';

import '../exceptions.dart' show ConfigException;
import 'agent_cli.dart';

extension ProviderChatGptAuth on AgentCli {
  /// The `/provider chatgpt oauth [headless] [--no-browser]` and
  /// `/provider chatgpt import [path]` branches: OAuth authenticates the
  /// user with their ChatGPT account via PKCE (the Codex CLI client id);
  /// import reads an existing `codex login` session file (`~/.codex/
  /// auth.json` by default) and lands it in the same secure-store slot —
  /// no browser round-trip (issue #1704). Both store access + refresh
  /// tokens as one JSON blob in the account's own secure-store slot.
  /// Returns true when the command targeted either flow.
  /// [noBrowser] skips the interactive flow's automatic browser launch —
  /// the URL prints prominently instead (gh-1450).
  /// Internal: shared across the agent_cli facade files.
  @internal
  bool startChatGptOAuthArg(List<String> args) {
    if (args.first != 'chatgpt') return false;
    if (args.length < 2 || (args[1] != 'oauth' && args[1] != 'import')) {
      return false;
    }
    if (args[1] == 'import') {
      final operands = args.skip(2).toList();
      if (operands.length > 1 || operands.any((o) => o.startsWith('-'))) {
        io.writeln('usage: /provider chatgpt import [path]');
        return true;
      }
      unawaited(
        handleChatGptImportCommand(operands.isEmpty ? null : operands.first),
      );
      return true;
    }
    final options = args.skip(2).toList();
    final headless = options.contains('headless');
    final noBrowser = options.contains('--no-browser');
    if (options.any((o) => o != 'headless' && o != '--no-browser')) {
      io.writeln('usage: /provider chatgpt oauth [headless] [--no-browser]');
      return true;
    }
    unawaited(
      handleChatGptOAuthCommand(headless: headless, noBrowser: noBrowser),
    );
    return true;
  }

  /// Runs the ChatGPT OAuth flow and saves the resulting credentials.
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> handleChatGptOAuthCommand({
    required bool headless,
    bool noBrowser = false,
  }) async {
    if (providerFlowActive) return;
    providerFlowActive = true;
    try {
      await _runChatGptOAuthCommand(headless: headless, noBrowser: noBrowser);
    } finally {
      providerFlowActive = false;
      promptLineBuffer.clear();
    }
  }

  Future<void> _runChatGptOAuthCommand({
    required bool headless,
    bool noBrowser = false,
  }) async {
    final spec = providerCatalog['chatgpt']!;

    // Existing ChatGPT accounts first: pick one to switch to, or sign in
    // again. One identity per auth domain (#1706): the sign-in re-auths
    // THE domain record (a typed name renames it) — it never mints a
    // second entry. The headless variant skips the picker: it is the
    // scripted sign-in form (its stdin carries the redirect URL);
    // saved accounts switch via `/provider <name>`.
    if (!headless) {
      final registry = config.customProviders;
      final accounts = [
        for (final entry in registry?.entries ?? const <CustomProviderEntry>[])
          if (entry.apiType == spec.name) entry,
      ];
      if (accounts.isNotEmpty) {
        final choice = await pickOption('ChatGPT account', [
          for (final entry in accounts)
            (entry.name, entry.name, '${entry.baseUrl} · ${entry.modelId}'),
          ('add', 'sign in again (re-auth)', 're-run the OAuth sign-in'),
        ]);
        if (choice == null) {
          io.writeln('ChatGPT connect cancelled');
          return;
        }
        if (choice != 'add') {
          await switchToSavedProvider(registry!.find(choice)!);
          return;
        }
      }
    }

    final exchangeFn = config.chatGptOAuthExchangeFn ?? _defaultChatGptExchange;

    ChatGptOAuthCredentials? credentials;
    if (headless) {
      credentials = await _runChatGptHeadlessOAuth(exchangeFn: exchangeFn);
    } else {
      credentials = await runChatGptOAuthCliFlow(
        onStatus: io.writeln,
        exchangeFn: exchangeFn,
        shouldOpenBrowserFn: () =>
            shouldLaunchBrowser(noBrowserFlag: noBrowser),
      );
    }

    if (credentials == null) return;

    await applyChatGptOAuthCredentials(spec, credentials);
  }

  Future<ChatGptOAuthCredentials> _defaultChatGptExchange({
    required String code,
    required String redirectUri,
    required String verifier,
  }) => exchangeChatGptAuthorizationCode(
    code: code,
    redirectUri: redirectUri,
    codeVerifier: verifier,
  );

  /// Headless ChatGPT OAuth: no localhost server — the user opens the URL,
  /// authorizes, and pastes the FULL redirect URL they land on (it carries
  /// the code and state as query parameters).
  Future<ChatGptOAuthCredentials?> _runChatGptHeadlessOAuth({
    required Future<ChatGptOAuthCredentials> Function({
      required String code,
      required String redirectUri,
      required String verifier,
    })
    exchangeFn,
  }) async {
    final verifier = generateChatGptPkceVerifier();
    final state = generateChatGptState();
    // gh-2797: the one canonical loopback builder — the pasted redirect
    // and the exchange must carry the same URI the authorize URL did.
    final redirectUri = chatGptLoopbackCallbackUri(1455).toString();
    final authUrl = buildChatGptAuthorizeUrl(
      redirectUri: redirectUri,
      codeChallenge: generateChatGptPkceChallenge(verifier),
      state: state,
    );

    io.writeln(
      'ChatGPT OAuth (headless): open this URL in a browser, authorize, '
      'then paste the FULL redirect URL you land on '
      '(it starts with $redirectUri):',
    );
    io.writeln(authUrl.toString());

    final pasted = await askLine('redirect URL: ');
    if (pasted == null || pasted.trim().isEmpty) {
      io.writeln('ChatGPT OAuth cancelled');
      return null;
    }
    final uri = Uri.tryParse(pasted.trim());
    final code = uri?.queryParameters['code'];
    final callbackState = uri?.queryParameters['state'];
    if (code == null || code.isEmpty || callbackState != state) {
      io.writeln(
        'invalid redirect URL (missing code or bad state) — '
        'ChatGPT OAuth aborted',
      );
      return null;
    }

    try {
      return await exchangeFn(
        code: code,
        redirectUri: redirectUri,
        verifier: verifier,
      );
    } on ConfigException catch (e) {
      io.writeln('ChatGPT OAuth failed: ${e.message}');
      return null;
    }
  }

  /// Saves OAuth-derived ChatGPT credentials and switches to the Codex
  /// backend so the session is usable at once. The account also lands in
  /// the provider registry (name prompt included) like every other
  /// connected provider — without the entry it never showed in `/provider`.
  /// ONE identity per auth domain (issue #1706): the entry is resolved by
  /// base URL / canonical name BEFORE the prompt, and the login lands on
  /// it — Enter re-auths the existing entry and keeps its model, a typed
  /// new name RENAMES it (the base-URL convention: rename keeps the
  /// entry) and re-runs the guided model pick. The registry never grows a
  /// custom-named twin of the chatgpt record; the renamed entry's
  /// credentials live in its own name-scoped key slot, so a refresh-token
  /// rotation never writes a slot another record reads.
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> applyChatGptOAuthCredentials(
    ProviderSpec spec,
    ChatGptOAuthCredentials credentials,
  ) async {
    io.writeln('ChatGPT authorized');
    final encoded = credentials.encode();
    final registry = config.customProviders;
    // Alias resolution on the write path (#706): an existing record of
    // the SAME auth domain — exact base URL or an alias spelling of the
    // provider id (`chatgpt` / `chatgpt.com`) constrained to this
    // backend's dialect or endpoint — receives this login. Minting a
    // second record for one domain is how the /model picker grew twin
    // identities both marked current; a same-named entry on another
    // backend (proxy) is NOT this domain and never receives the blob.
    final existing = registry != null
        ? (entryForBaseUrl(registry, spec.defaultBaseUrl) ??
              entryForCanonicalName(
                registry,
                spec.name,
                apiType: spec.name,
                baseUrl: spec.defaultBaseUrl,
              ))
        : null;
    final fallback = existing?.name ?? codeMieHostName(spec.defaultBaseUrl);
    // A cancel keeps the fallback — the OAuth credentials are already
    // minted and stored.
    final name =
        (registry == null
            ? fallback
            : (await askConnectProviderName(
                fallback,
                sameBaseUrl: spec.defaultBaseUrl,
                // The alias-resolved record of the same domain may carry
                // a variant base URL — landing on it is the point of
                // alias resolution, not a name clash.
                allowClash: (clash) => clash == existing,
              ))) ??
        fallback;
    // Re-auth stores into the entry's own slot (a legacy entry keeps its
    // env-name slot); a new account scopes its slot by name. A typed name
    // that differs from the resolved record is a RENAME (#1706): the old
    // record is dropped first so the domain keeps exactly one entry —
    // the edit wizard's rename shape (drop old, save under the new name).
    final renamed = existing != null && name != existing.name;
    if (renamed) {
      registry!.entries.removeWhere((e) => e.name == existing.name);
    }
    final keyName =
        registry?.find(name)?.keyName ??
        CustomProviderRegistry.keyNameFor(
          spec.defaultBaseUrl,
          providerName: name,
        );
    await storeProviderToken(
      spec,
      spec.defaultBaseUrl,
      encoded,
      keyName: keyName,
    );

    // Guided model pick for a NEW account or a RENAME (a new name is a
    // fresh setup of the one domain entry): the live Codex /models
    // answer under the fresh credentials; cancel (or a failed/empty
    // fetch) keeps the bundled default. A re-login to the SAME entry
    // keeps its last-used model.
    final sameAccount = existing != null && name == existing.name;
    final modelId = sameAccount
        ? existing.modelId
        : (await _pickChatGptModel(spec, encoded) ?? chatGptCodexDefaultModel);

    if (registry != null) {
      // The login lands on the ONE domain record (in place — `add` both
      // re-orders and rejects reserved-named domain ghosts, #706); a
      // rename already dropped the old spelling above, so `add` saves
      // the entry under its new name (#1706 — never a second record).
      final target = registry.find(name);
      if (target == null) {
        registry.add(
          CustomProviderEntry(
            name: name,
            apiType: spec.name,
            baseUrl: spec.defaultBaseUrl,
            modelId: modelId,
            keyName: keyName,
          ),
        );
      } else {
        target
          ..modelId = modelId
          ..keyName = keyName;
      }
      activeCustomName = name;
      io.writeln('saved provider $name (listed first in /provider)');
    }
    await switchProvider(
      spec,
      spec.defaultBaseUrl,
      modelId,
      token: encoded,
      tokenKeyName: keyName,
    );
  }

  /// The live Codex `/models` pick for a NEW ChatGPT account: the ids
  /// under the fresh credentials, answered by
  /// [AgentCliConfig.modelsFetcher] when injected (tests), else the real
  /// dialect. Null = keep the bundled default.
  Future<String?> _pickChatGptModel(ProviderSpec spec, String key) async {
    final List<String> ids;
    try {
      final fetch = config.modelsFetcher;
      ids = fetch != null
          ? await fetch(spec.defaultBaseUrl, apiKey: key)
          : await fetchProviderModelIds(spec.name, spec.defaultBaseUrl, key);
    } on Object {
      return null;
    }
    if (ids.isEmpty) return null;
    return pickOption('ChatGPT model', [for (final id in ids) (id, id, '')]);
  }

  /// Persists refreshed ChatGPT OAuth credentials: the access token rotates
  /// on refresh, so the fresh blob replaces the stored one (and the live
  /// session key) — the next start resolves it like the initial grant.
  /// The write lands in the ACTIVE account's own key slot: with several
  /// ChatGPT entries on one endpoint, a shared legacy slot would let
  /// account A's refresh clobber account B's blob.
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> persistChatGptCredentials(String encoded) async {
    apiKey = encoded;
    final spec = providerCatalog['chatgpt']!;
    final active = activeCustomName;
    final keyName =
        (active == null
            ? null
            : config.customProviders?.find(active)?.keyName) ??
        spec.apiKeyEnvNames.first;
    await storeProviderToken(
      spec,
      spec.defaultBaseUrl,
      encoded,
      keyName: keyName,
    );
  }
}
