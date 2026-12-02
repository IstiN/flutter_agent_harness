/// The OpenRouter provider branch of `/provider`: the browser OAuth flow
/// (loopback callback + code exchange), the headless OAuth variant, the
/// API-key flow, and the auth-method choice. A facade library importing
/// `agent_cli.dart`, so the extension reaches the class's public/@internal
/// surface with no other change.
library;

import 'dart:async';

import 'package:meta/meta.dart';

import '../exceptions.dart';
import '../model_roles/provider_catalog.dart';
import '../providers/openrouter_oauth.dart';

import 'custom_providers.dart';
import 'openrouter_oauth_server.dart';
import 'provider_flow.dart';

import 'agent_cli.dart';

extension ProviderOpenRouterAuth on AgentCli {
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<OpenRouterOAuthKey> defaultOpenRouterExchange({
    required String code,
    required String codeVerifier,
    String? label,
  }) => exchangeOpenRouterCode(code, codeVerifier: codeVerifier, label: label);

  /// The `/provider openrouter ...` dispatcher. Supports:
  ///
  /// - `/provider openrouter` (no args) — asks whether to use OAuth or an API key.
  /// - `/provider openrouter oauth [headless] [--no-browser]` — browser OAuth flow.
  /// - `/provider openrouter <baseUrl> [token]` — API-key flow.
  ///
  /// Returns true when the command targeted OpenRouter.
  /// Internal: shared across the agent_cli facade files.
  @internal
  bool startOpenRouterArg(List<String> args) {
    if (args.first != 'openrouter') return false;

    // Explicit OAuth subcommand.
    if (args.length >= 2 && args[1] == 'oauth') {
      final options = args.skip(2).toList();
      final headless = options.contains('headless');
      final noBrowser = options.contains('--no-browser');
      if (options.any((o) => o != 'headless' && o != '--no-browser')) {
        io.writeln(
          'usage: /provider openrouter oauth [headless] [--no-browser]',
        );
        return true;
      }
      unawaited(
        _handleOpenRouterOAuthCommand(headless: headless, noBrowser: noBrowser),
      );
      return true;
    }

    // No args: show the OAuth vs API-key picker.
    if (args.length == 1) {
      unawaited(handleOpenRouterAuthMethodChoice());
      return true;
    }

    // API-key form: let the catalog switch handle <baseUrl> [token].
    return false;
  }

  /// Prompts the user to pick OpenRouter OAuth or API-key auth, then runs the
  /// chosen flow. A key that already resolves for the default endpoint
  /// (environment value, endpoint-scoped store entry, or legacy env-name
  /// store entry — the same chain startup uses) is offered first: opening a
  /// fresh session and running `/provider openrouter` must not force a
  /// re-auth when a stored key works. The sub-flows manage
  /// [providerFlowActive] themselves, so this picker releases the gate
  /// before handing off.
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> handleOpenRouterAuthMethodChoice() async {
    if (providerFlowActive) return;
    providerFlowActive = true;
    try {
      final spec = providerCatalog['openrouter'];
      final storedKey = spec == null
          ? null
          : providerKeyFor(spec, spec.defaultBaseUrl);
      final choices = [
        if (storedKey != null)
          (
            'stored',
            'Use stored key',
            'already saved — no need to authorize again',
          ),
        ('oauth', 'Browser OAuth', 'authorize via openrouter.ai'),
        ('key', 'API key', 'paste your OpenRouter API key'),
      ];
      final choice = await pickOption('OpenRouter sign-in method', choices);
      if (choice == null) {
        io.writeln('OpenRouter setup cancelled');
        return;
      }
      // Release the flow gate so the sub-flow can take its own lock.
      providerFlowActive = false;
      switch (choice) {
        case 'stored':
          // A catalog switch: the previously-active custom entry must stop
          // receiving `/model` memory updates.
          activeCustomName = null;
          await switchProvider(
            spec!,
            spec.defaultBaseUrl,
            agent.state.model.id,
          );
        case 'oauth':
          await _handleOpenRouterOAuthCommand(headless: false);
        default:
          await _runOpenRouterApiKeyFlow();
      }
    } finally {
      providerFlowActive = false;
      promptLineBuffer.clear();
    }
  }

  /// The API-key branch of the OpenRouter auth-method picker: asks for an API
  /// key and switches to the default OpenRouter endpoint with it. On a first
  /// connect (no saved entry for the endpoint yet) the key becomes a saved
  /// named entry — the same shape the OAuth connect and the custom wizard
  /// produce, with the provider-name step every add flow offers.
  Future<void> _runOpenRouterApiKeyFlow() async {
    final spec = providerCatalog['openrouter'];
    if (spec == null) {
      io.writeln('OpenRouter provider not found in catalog');
      return;
    }
    final key = await askLine('OpenRouter API key: ', secret: true);
    if (key == null || key.trim().isEmpty) {
      io.writeln('OpenRouter setup cancelled');
      return;
    }
    final registry = config.customProviders;
    final existing = registry != null
        ? entryForBaseUrl(registry, spec.defaultBaseUrl)
        : null;
    if (registry == null || existing != null) {
      // No registry to hold an entry — or an entry already serves the
      // endpoint (re-keying keeps its name and model memory): the plain
      // catalog switch stores the key under the endpoint-scoped slot.
      // `/model` memory continues on that entry when it exists; without
      // one this is a plain catalog switch (no entry to record into).
      activeCustomName = existing?.name;
      await switchProvider(
        spec,
        spec.defaultBaseUrl,
        agent.state.model.id,
        token: key.trim(),
      );
      return;
    }
    final name = await askConnectProviderName(
      registry.deriveName(spec.defaultBaseUrl),
      sameBaseUrl: spec.defaultBaseUrl,
    );
    if (name == null) {
      io.writeln('OpenRouter setup cancelled');
      return;
    }
    await applyCustomProviderSetup(
      CustomProviderSetup(
        spec: spec,
        baseUrl: spec.defaultBaseUrl,
        name: name,
        modelId: agent.state.model.id,
        token: key.trim(),
      ),
    );
  }

  /// Runs the OpenRouter OAuth flow and saves the resulting key.
  ///
  /// When [headless] is true, prints a URL the user opens manually and prompts
  /// for the authorization code OpenRouter displays. Otherwise starts a local
  /// HTTP server, opens the browser, captures the callback, and exchanges the
  /// code automatically. [noBrowser] (the `--no-browser` flag) skips the
  /// automatic launch — the URL prints prominently instead (gh-1450).
  ///
  /// [exchangeFn] is injectable for tests; production uses [exchangeOpenRouterCode].
  Future<void> _handleOpenRouterOAuthCommand({
    required bool headless,
    bool noBrowser = false,
  }) async {
    if (providerFlowActive) return;
    providerFlowActive = true;
    try {
      await _runOpenRouterOAuthCommand(
        headless: headless,
        noBrowser: noBrowser,
      );
    } finally {
      providerFlowActive = false;
      promptLineBuffer.clear();
    }
  }

  Future<void> _runOpenRouterOAuthCommand({
    required bool headless,
    bool noBrowser = false,
  }) async {
    final spec = providerCatalog['openrouter'];
    if (spec == null) {
      io.writeln('OpenRouter provider not found in catalog');
      return;
    }

    final exchangeFn =
        config.openRouterOAuthExchangeFn ?? defaultOpenRouterExchange;

    OpenRouterOAuthKey? key;
    if (headless) {
      key = await _runOpenRouterHeadlessOAuth(exchangeFn: exchangeFn);
    } else {
      key = await runOpenRouterOAuthCliFlow(
        onStatus: io.writeln,
        exchangeFn: exchangeFn,
        shouldOpenBrowserFn: () =>
            shouldLaunchBrowser(noBrowserFlag: noBrowser),
      );
    }

    if (key == null) return;

    await applyOpenRouterOAuthKey(spec, key);
  }

  /// Headless OAuth: show the URL, ask the user to paste the code, exchange it.
  Future<OpenRouterOAuthKey?> _runOpenRouterHeadlessOAuth({
    required Future<OpenRouterOAuthKey> Function({
      required String code,
      required String codeVerifier,
      String? label,
    })
    exchangeFn,
  }) async {
    final verifier = generateOpenRouterCodeVerifier();
    final challenge = generateOpenRouterCodeChallenge(verifier);
    final authUrl = buildOpenRouterAuthUrl(
      codeChallenge: challenge,
      keyLabel: openRouterDefaultKeyLabel,
    );

    io.writeln(
      'OpenRouter OAuth (headless): open this URL in a browser, authorize, '
      'then paste the code shown on screen:',
    );
    io.writeln(authUrl.toString());

    final code = await askLine('authorization code: ');
    if (code == null || code.trim().isEmpty) {
      io.writeln('OpenRouter OAuth cancelled');
      return null;
    }
    io.writeln('authorization code received, exchanging for API key...');

    try {
      return await exchangeFn(
        code: code.trim(),
        codeVerifier: verifier,
        label: openRouterDefaultKeyLabel,
      );
    } on ConfigException catch (e) {
      io.writeln('OpenRouter OAuth failed: ${e.message}');
      return null;
    }
  }

  /// Saves an OAuth-derived OpenRouter key and switches to OpenRouter. The
  /// org is also saved as a registry entry — a connected provider must show
  /// in the `/provider` picker and survive restarts like every other one
  /// (CodeMie/dial already do); without the entry the key was only stored
  /// and OpenRouter stayed invisible in the list.
  ///
  /// The key persists under the ENDPOINT-SCOPED store name
  /// (`FA_KEY_OPENROUTER_AI`), the same slot the registry entry references
  /// and the first store slot startup resolution reads. Storing under the
  /// spec's env name (`OPENROUTER_API_KEY`, the legacy fallback) kept a
  /// stale scoped entry from an older manual paste SHADOWING the fresh
  /// OAuth key in every new session — the new window resolved the old,
  /// often revoked, key and looked "logged out".
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> applyOpenRouterOAuthKey(
    ProviderSpec spec,
    OpenRouterOAuthKey key,
  ) async {
    io.writeln('OpenRouter authorized');
    final keyName = CustomProviderRegistry.keyNameFor(spec.defaultBaseUrl);
    await storeProviderToken(
      spec,
      spec.defaultBaseUrl,
      key.key,
      keyName: keyName,
    );
    // An explicit connect ALWAYS asks for the display name — Enter keeps
    // the existing entry for a same-account key refresh, a new name creates
    // a separate entry for a second account. The key is already minted and
    // stored above, so a cancel keeps the host-derived default.
    final registry = config.customProviders;
    String? name;
    if (registry != null) {
      name = await askConnectProviderName(
        codeMieHostName(spec.defaultBaseUrl),
        sameBaseUrl: spec.defaultBaseUrl,
      );
    }
    saveCatalogConnectEntry(spec, name: name);
    // already active (not just any openai-completions endpoint).
    final isOpenRouterActive =
        activeCustomName == null &&
        agent.state.model.provider == spec.name &&
        agent.state.model.baseUrl == spec.defaultBaseUrl;
    if (isOpenRouterActive) {
      apiKey = key.key;
      explicitToken = true;
      streamFunction = catalogStreamFunction(
        spec.kind,
        key.key,
        // The guard above pinned this to the catalog identity.
        providerName: spec.name,
      );
      agent.streamFunction = streamFunction;
      io.writeln('OpenRouter key updated for current session');
    } else {
      // Switch to OpenRouter so the key is immediately usable.
      await switchProvider(
        spec,
        spec.defaultBaseUrl,
        agent.state.model.id,
        token: key.key,
        tokenKeyName: keyName,
      );
    }
    if (key.settingsUrl != null) {
      io.writeln('key settings: ${key.settingsUrl}');
    }
  }
}
