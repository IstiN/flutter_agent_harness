/// The provider/key management section of [AgentCli]: the `/provider` and
/// `/key` commands, the guided custom-provider flow glue, the TUI provider
/// picker, and the key-status helpers. Split out of `agent_cli.dart` to
/// keep that file under the repo's 2800-line size gate. A facade library
/// importing `agent_cli.dart`, so the extension reaches the class's
/// public/@internal surface with no other change.
library;

import 'dart:async';

import 'package:meta/meta.dart';

import '../agent/agent_loop.dart';
import '../exceptions.dart';
import '../model.dart';
import '../model_roles/model_roles.dart';
import '../providers/codemie_sso.dart';
import '../providers/dial.dart';
import '../providers/copilot_oauth.dart' show copilotChainProviderKind;
import '../providers/models_for_endpoint.dart';
import '../secrets/secure_key_store.dart';

import 'agent_cli.dart';
import 'codemie_sso_server.dart';
import 'custom_providers.dart';
import 'openrouter_oauth_server.dart';
import 'fa_tui_stub.dart' if (dart.library.io) 'fa_tui.dart';
import 'provider_flow.dart';
import 'tui_repl.dart';

typedef LabelRun = ({String label, Future<String?> Function() run});
typedef StringStringPair = (String, String);

/// Implementation members of [AgentCli] for provider and key management.
/// Internal: shared across the agent_cli facade files.
extension AgentCliProviderCommands on AgentCli {
  /// Starts the guided custom-provider setup (or edit, when the `initial*`
  /// prefills and [editName] are set) without awaiting it: the REPL loop
  /// must keep reading lines so the flow's prompts can be answered
  /// (awaiting it here would deadlock the loop on the first question).
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void>? startProviderFlow({
    String? initialType,
    String? initialBaseUrl,
    String? initialName,
    String? initialModelId,
    String? editName,
    LabelRun? reauth,
  }) {
    if (providerFlowActive) return null;
    providerFlowActive = true;
    // The future is surfaced (line-mode fresh-install redraw chains on it)
    // while staying fire-and-forget for every slash-command caller: the
    // REPL loop must keep reading lines so the flow's prompts can be
    // answered (awaiting it would deadlock the loop on the first question).
    final done =
        runCustomProviderFlow(
          io,
          CustomProviderFlowConfig(
            askLine: askLine,
            pickOption: pickOption,
            fetchModels: fetchModelsForFlow,
            applyResult: (setup) =>
                applyCustomProviderSetup(setup, editName: editName),
            currentModelId: () => agent.state.model.id,
            rolesActive: config.modelRolesResolver != null,
            deriveName: (baseUrl) =>
                config.customProviders?.deriveName(baseUrl) ?? 'custom',
            initialType: initialType,
            initialBaseUrl: initialBaseUrl,
            initialName: initialName,
            initialModelId: initialModelId,
            editName: editName,
            reauth: reauth,
          ),
        ).whenComplete(() {
          providerFlowActive = false;
          // Leftover buffered lines are flow answers, not user prompts.
          promptLineBuffer.clear();
        });
    unawaited(done);
    return done;
  }

  /// Fresh-install gate (issue #969): the executable flagged a REPL boot
  /// with nothing configured and no key anywhere — open the add-provider
  /// choice before the first prompt, so the user adds a provider instead
  /// of staring at the default provider's "no key set" noise. Issue #1705:
  /// the choice comes FIRST — the same list the `/add-provider` picker
  /// shows; only `Custom` continues into the api-type wizard
  /// `/provider custom` opens. Fire-and-forget like every
  /// flow start: the REPL loop answers the prompts. Piped input (and
  /// headless, which never gets the flag) never enters the wizard.
  /// Returns the flow's future (null when the boot is not fresh) so the
  /// line-mode entry can redraw the idle prompt when it settles — the flow
  /// completes outside `handleLine`, when the loop is parked reading the
  /// next line.
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void>? maybeStartFreshInstallProviderFlow() {
    if (!config.freshInstallProviderFlow || !io.isInteractive) return null;
    return handleFreshInstallProviderChoice();
  }

  /// The Edit/Delete picker for a custom provider entry.
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> providerEditOrDelete(CustomProviderEntry entry) async {
    io.writeln('provider ${entry.name} (${entry.baseUrl})');
    final choice = await pickOption('action', [
      ('edit', 'Edit provider', 'change base URL, name, key, or model'),
      ('delete', 'Delete provider', 'remove from the registry'),
    ]);
    if (choice == null) return;
    await _providerDeleteOrEdit(entry, choice);
  }

  /// Dispatches the picked action of [providerEditOrDelete]: delete runs
  /// its confirmation flow; everything else opens the edit wizard.
  Future<void> _providerDeleteOrEdit(
    CustomProviderEntry entry,
    String choice,
  ) async {
    if (choice == 'delete') {
      await _deleteProviderWithConfirmation(entry);
      return;
    }
    startProviderEditWizard(entry);
  }

  /// The edit wizard (prefilled from the entry when editing one, else from
  /// the active provider). The entry's own baseUrl/modelId/name MUST win
  /// over the live model — otherwise editing a non-active entry shows the
  /// wrong defaults (a kimi-active session editing the codemie entry would
  /// pre-fill Kimi's URL and model into the codemie wizard).
  /// Internal: shared across the agent_cli facade files.
  @internal
  void startProviderEditWizard(CustomProviderEntry? entry) {
    final model = agent.state.model;
    final spec = entry != null
        ? entry.spec
        : (resolveCliProviderSpec(model.provider) ??
              providerCatalog['openai']!);
    startProviderFlow(
      initialType: entry?.apiType ?? spec.name,
      initialBaseUrl: entry?.baseUrl ?? model.baseUrl,
      initialName: entry?.name,
      initialModelId: entry?.modelId ?? model.id,
      editName: entry?.name,
      reauth: _editReauthOption(entry),
    );
  }

  /// The browser re-authorization choice for the edit wizard's key step:
  /// the same sign-in choice the connect flow offers, so the user can
  /// renew an expired credential without losing the entry. OpenRouter and
  /// CodeMie (any auth method — SSO entries as well as legacy entries
  /// whose `authMethod` was never recorded) get the picker; every other
  /// entry edits the key manually.
  LabelRun? _editReauthOption(CustomProviderEntry? entry) {
    if (entry == null) return null;
    final orSpec = providerCatalog['openrouter'];
    if (orSpec != null &&
        (entry.apiType == 'openrouter' ||
            entry.baseUrl == orSpec.defaultBaseUrl)) {
      return (
        label: 'Browser OAuth (openrouter.ai)',
        run: _mintOpenRouterOAuthKey,
      );
    }
    // CodeMie: detected by the `/code-assistant-api/` URL marker — works
    // for legacy entries whose `authMethod` was never recorded too. The
    // picker still offers "Enter a new API key" for users who want to
    // paste a fresh cookie/JWT instead of opening the browser.
    if (entry.baseUrl.contains('/code-assistant-api/')) {
      return (label: 'Browser SSO (CodeMie)', run: _mintCodeMieSsoCookie);
    }
    return null;
  }

  /// Runs the browser OpenRouter OAuth flow and returns only the minted
  /// key: the edit wizard's own apply path persists it under the entry's
  /// key slot and switches, so the connect-time [applyOpenRouterOAuthKey]
  /// (which stores + switches immediately) does not fit here.
  Future<String?> _mintOpenRouterOAuthKey() async {
    final exchangeFn =
        config.openRouterOAuthExchangeFn ?? defaultOpenRouterExchange;
    final key = await runOpenRouterOAuthCliFlow(
      onStatus: io.writeln,
      exchangeFn: exchangeFn,
    );
    return key?.key;
  }

  /// Runs the CodeMie SSO login and returns only the freshly minted cookie
  /// string. Mirrors [_mintOpenRouterOAuthKey]: the edit wizard's own apply
  /// path persists it under the entry's key slot and switches, so the
  /// connect-time [applyCodeMieSsoCredentials] (which also saves a
  /// registry entry and asks for a name) does not fit here.
  Future<String?> _mintCodeMieSsoCookie() async {
    // No argv surface on the editor path: the default policy
    // (FA_NO_BROWSER env + headless auto-detect) governs the launch.
    final authenticate =
        config.codeMieSsoAuthenticateFn ??
        (url, onStatus) =>
            runCodeMieSsoCliFlow(codeMieUrl: url, onStatus: onStatus);
    final creds = await authenticate(defaultCodeMieBaseUrl, io.writeln);
    if (creds == null) return null;
    // gh-2795: the browser flow may now return a JWT credential. The edit
    // wizard's key slot stores a COOKIE value; a JWT result has no cookie
    // representation — the Bearer form must ride the saved JWT entry
    // instead, so a JWT mint aborts the cookie-shaped apply explicitly
    // instead of storing a mis-shaped key.
    if (creds is! CodeMieCookieCredentials) {
      io.writeln(
        'CodeMie browser login returned a ${creds.authType.name} '
        'credential — cookie-shaped edit requires the SSO cookie form',
      );
      return null;
    }
    final cookie = creds.authToken;
    if (cookie.isEmpty) {
      io.writeln('CodeMie SSO carried no cookies — aborted');
      return null;
    }
    return cookie;
  }

  /// Deletes [entry] after a y/N confirmation.
  Future<void> _deleteProviderWithConfirmation(
    CustomProviderEntry entry,
  ) async {
    io.writeln(
      'Delete provider ${entry.name} (${entry.baseUrl}, model: ${entry.modelId})?',
    );
    final answer = await pickOption('confirm delete', [
      ('y', 'Yes, delete', 'remove from the registry'),
      ('n', 'No, cancel', 'keep the provider'),
    ]);
    if (answer != 'y') return io.writeln('delete cancelled');
    await removeProvider(entry);
  }

  /// The flow's `/models` fetch with the same key resolution the provider
  /// switch uses (explicit token, else env → endpoint-scoped → legacy store).
  /// Failures answer an empty list: the flow falls back to manual entry.
  ///
  /// [mediaSlot] opts the fetch into catalog-side seeding — when set
  /// (e.g. `imageGeneration` for the image picker), the remote catalog's
  /// per-slot ids appear in the result even if `/v1/models` returns an
  /// empty list (which it always does for chat-only endpoints when
  /// picking image/video/tts/asr models).
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<List<String>> fetchModelsForFlow(
    ProviderSpec spec,
    String baseUrl, {
    String? token,
    String? mediaSlot,
  }) async {
    final key = token ?? providerKeyFor(spec, baseUrl) ?? '';
    try {
      final ids = await fetchProviderModelIds(spec.name, baseUrl, key);
      if (mediaSlot == null) return ids;
      // For media slots the picker must show ONLY the media models —
      // the chat endpoint's `/v1/models` answer is noise (chat ids like
      // MiniMax-M3 don't generate images). mergeFor with a mediaSlot
      // parameter drops the chat list and answers exactly the
      // catalog's per-slot media ids.
      final merged = remoteCatalogEnrichment.mergeFor(
        (
          ids,
          const <String, int>{},
          const <String, int>{},
          const <String, List<String>>{},
        ),
        spec.name,
        mediaSlot: [mediaSlot],
      );
      final (mergedIds, _, _, _) = merged;
      return mergedIds;
    } on Object {
      return const [];
    }
  }

  /// The shared model-list dispatch for the settings flows and the cache
  /// refresh: CodeMie endpoints list `/llm_models`, DIAL serves deployments
  /// (recording the reported limits), Copilot runs the token-exchange
  /// dialect (also recording the reported limits), everything else is an
  /// OpenAI-compatible `/models` ([AgentCliConfig.modelsFetcher] override
  /// included). Without this a DIAL/CodeMie pick dropped the user into
  /// manual model entry. [onCopilotReport] receives the Copilot fetch
  /// report (gh-1990) — the connect flow surfaces the empty-answer reason.
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<List<String>> fetchProviderModelIds(
    String providerName,
    String baseUrl,
    String key, {
    void Function(ModelsFetchReport report)? onCopilotReport,
  }) async {
    if (baseUrl.contains('/code-assistant-api/')) {
      return fetchCodeMieModels(
        baseUrl,
        key,
        // The active entry's project scopes the list (issue #1941) — only
        // when the fetch targets the endpoint the live model serves (the
        // shared sameEndpoint rule, so a trailing-slash twin still
        // matches), and a setup-time fetch of ANOTHER endpoint stays
        // unscoped.
        project: sameEndpoint(agent.state.model.baseUrl, baseUrl)
            ? agent.state.model.codeMieProject
            : null,
        client: modelFetchClient(providerName),
      );
    }
    if (providerName == dialDispatchHint) {
      return fetchDialModelsAndFeatures(baseUrl, apiKey: key);
    }
    // Identity by kind, not a name literal (issue #772): the branch fires
    // for the catalog name AND the adapter kind.
    if (resolveCliProviderSpec(providerName)?.kind == 'chatgpt-codex') {
      final (ids, _, _, _) = await fetchModelsForEndpoint(
        baseUrl,
        apiKey: key,
        provider: 'chatgpt',
        client: modelFetchClient('chatgpt'),
      );
      return ids;
    }
    if (providerName == copilotDispatchHint) {
      final (ids, report) = await fetchCopilotModelsAndLimits(
        baseUrl,
        apiKey: key,
      );
      onCopilotReport?.call(report);
      return ids;
    }
    final override = config.modelsFetcher;
    if (override != null) return override(baseUrl, apiKey: key);
    return fetchOpenAiCompatibleModels(
      baseUrl,
      apiKey: key,
      client: modelFetchClient(providerName),
    );
  }

  /// Applies a completed wizard: writes/updates the registry entry (and the
  /// secure-store key under the entry's own key name), then switches the
  /// provider. In edit mode ([editName]) the entry keeps its name and
  /// its existing key when no new token was typed.
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> applyCustomProviderSetup(
    CustomProviderSetup setup, {
    String? editName,
  }) async {
    final registry = config.customProviders;
    final modelId = setup.modelId.isNotEmpty
        ? setup.modelId
        : agent.state.model.id;
    final token = setup.token;
    final persisted = await persistSetupKey(setup, editName);
    final keyName = persisted.keyName;
    // Edit mode keeps the existing entry's auth method (SSO/JWT routing
    // is the more precise signal than key format — set explicitly by the
    // connect flows). New entries default to api-key.
    final existingEntry = (editName != null && registry != null)
        ? registry.find(editName)
        : null;
    final entry = await _recordSetupEntry(
      setup,
      registry,
      modelId: modelId,
      keyName: keyName,
      keyNotPersisted: persisted.keyNotPersisted,
      keyless: token == null && keyName == null,
      editName: editName,
      existingEntry: existingEntry,
    );
    // The key for the switch: the freshly typed token, else the entry's
    // stored key, else the env resolution inside switchProvider.
    final stored0 = entry?.keyName;
    final switchToken =
        token ?? (stored0 != null ? config.secureKeys?.read(stored0) : null);
    await _switchSetupEntry(
      setup,
      entry,
      modelId: modelId,
      keyName: keyName,
      switchToken: switchToken,
    );
  }

  /// The switch step of [applyCustomProviderSetup]: CodeMie endpoints route
  /// through the cookie/JWT-specific helpers (the generic switch would send
  /// a cookie as `Authorization: Bearer`, which CodeMie rejects); everything
  /// else takes the regular switch.
  Future<void> _switchSetupEntry(
    CustomProviderSetup setup,
    CustomProviderEntry? entry, {
    required String modelId,
    required String? keyName,
    required String? switchToken,
  }) async {
    final stored = entry?.keyName;
    final isCodeMie = setup.baseUrl.contains('/code-assistant-api/');
    if (!isCodeMie || switchToken == null) {
      await switchProvider(
        setup.spec,
        setup.baseUrl,
        modelId,
        token: switchToken,
        tokenKeyName: keyName,
        // The just-saved entry IS the identity: the switch must state it
        // (pin + gate keying) instead of silently meaning "catalog".
        customName: entry?.name,
        // gh-2660: the marker rides the immediate post-save switch too.
        keyless: entry?.keyless ?? false,
      );
      return;
    }
    // For legacy entries whose `authMethod` was never recorded (defaults
    // to apiKey) we fall back to key-format detection — a JWT-shaped
    // value is a JWT, everything else is treated as a SSO cookie.
    final authMethod = entry?.authMethod ?? CustomProviderAuthMethod.apiKey;
    final looksJwt = isCodeMieJwtToken(switchToken);
    final asSso = authMethod == CustomProviderAuthMethod.sso || !looksJwt;
    if (asSso) {
      await switchCodeMieProvider(
        setup.spec,
        setup.baseUrl,
        modelId,
        switchToken,
        stored ?? '',
        // The saved entry's project rides the rebuilt model (issue #1941):
        // an edit-mode re-save must not silently drop the selection and
        // fall back to the user's DEFAULT project.
        project: entry?.project,
        providerName: entry?.name ?? 'codemie',
      );
      return;
    }
    await switchCodeMieJwtProvider(
      setup.spec,
      setup.baseUrl,
      modelId,
      switchToken,
      stored ?? '',
      // Same project parity on the JWT leg (issue #1941).
      project: entry?.project,
      providerName: entry?.name ?? 'codemie',
    );
  }

  /// The registry step of [applyCustomProviderSetup]: writes (or renames
  /// on edit) the entry and returns it, or null without a registry.
  /// [keyNotPersisted] carries the gh-1679 degradation marker onto the
  /// recorded entry (a typed token that never reached the durable store),
  /// or clears it after a successful persist.
  Future<CustomProviderEntry?> _recordSetupEntry(
    CustomProviderSetup setup,
    CustomProviderRegistry? registry, {
    required String modelId,
    required String? keyName,
    required bool keyNotPersisted,
    required bool keyless,
    required String? editName,
    required CustomProviderEntry? existingEntry,
  }) async {
    if (registry == null) return null;
    // Renaming on edit: drop the old entry so the new name replaces it.
    if (editName != null && setup.name != editName) {
      registry.entries.removeWhere((e) => e.name == editName);
      io.writeln('renamed provider $editName to ${setup.name}');
    }
    // The wizard-owned fields (name/apiType/baseUrl/modelId/keyName) come
    // from the setup; in edit mode the hand-configured ones (authMethod,
    // authHeader, the issue #1398 tuning keys) carry over from the
    // existing entry — the wizard does not ask about them and must not
    // silently drop them.
    var entry = CustomProviderEntry(
      name: setup.name,
      apiType: setup.spec.name,
      baseUrl: setup.baseUrl,
      modelId: modelId,
      keyName: keyName,
    );
    if (existingEntry != null) {
      entry = mergeEditedCustomProviderEntry(
        existing: existingEntry,
        updated: entry,
      );
    }
    entry.keyNotPersisted = keyNotPersisted;
    // gh-2660: a save with no typed token and no key slot records the
    // DELIBERATE keyless intent (the marker the roles pins read). Any
    // typed token — even a session-only one that could not persist — is a
    // named credential and clears the marker.
    entry.keyless = keyless;
    // The wizard persists via its own switch-time fire (below); only the
    // extension flows use the persisting variant of the shared helper.
    await saveCustomProviderEntry(entry, persist: false);
    if (editName == null) {
      io.writeln('saved provider ${entry.name} (listed first in /provider)');
    }
    return entry;
  }

  /// The registry-append seam shared by the custom wizard
  /// ([_recordSetupEntry]) and the extension provider flows: adds [entry]
  /// and marks it the active custom provider. [persist] additionally
  /// notifies [AgentCliConfig.onProviderChanged] — the callback the
  /// executable persists the `customProviders:` config section on — which
  /// only the extension flows need (the wizard fires at switch time).
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> saveCustomProviderEntry(
    CustomProviderEntry entry, {
    bool persist = true,
  }) async {
    final registry = config.customProviders;
    if (registry == null) return;
    registry.add(entry);
    activeCustomName = entry.name;
    if (persist) {
      await config.onProviderChanged?.call(providerKind, apiKey);
    }
  }

  /// The secure-store key name a setup entry should carry: a same-name edit
  /// keeps the entry's existing store name (stable key slot); a new entry
  /// (or a rename) gets a NAME-scoped one, so several accounts on the same
  /// endpoint keep separate keys instead of overwriting one host-scoped
  /// entry.
  @internal
  String setupKeyName(CustomProviderSetup setup, String? editName) {
    final keyName = _reusedSetupEntry(setup, editName)?.keyName;
    return keyName ??
        CustomProviderRegistry.keyNameFor(
          setup.baseUrl,
          providerName: setup.name,
        );
  }

  /// The saved entry whose store key a setup edit reuses: only a same-name
  /// edit of an existing entry (a rename is a new key slot).
  CustomProviderEntry? _reusedSetupEntry(
    CustomProviderSetup setup,
    String? editName,
  ) {
    if (editName == null || setup.name != editName) return null;
    return config.customProviders?.find(editName);
  }

  /// Switches to a saved registry entry (picker or typed `/provider <name>`):
  /// restores its last-used model and marks it active. CodeMie endpoints
  /// (detected by the `/code-assistant-api(/|$)` URL marker — RULE-M,
  /// gh-2424: the regex also admits the `/v1`-less spelling
  /// `codeMieApiBase` normalizes to) are routed to
  /// [switchToSavedCodeMieProvider], which distinguishes SSO cookie auth from
  /// JWT Bearer auth; other entries use the regular provider switch.
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> switchToSavedProvider(CustomProviderEntry entry) async {
    if (isCodeMieBaseUrl(entry.baseUrl)) {
      await switchToSavedCodeMieProvider(entry);
      return;
    }
    final keyName = entry.keyName;
    final token = keyName != null ? config.secureKeys?.read(keyName) : null;
    await switchProvider(
      entry.spec,
      entry.baseUrl,
      entry.modelId,
      token: token,
      tokenKeyName: keyName,
      authHeader: entry.authHeader,
      customName: entry.name,
      // gh-2660: a deliberate no-credential save pins keyless — a stale
      // value under the endpoint's deterministic slot is never read.
      keyless: entry.keyless,
    );
  }

  /// Per-provider model memory: while a saved custom provider is active, a
  /// `/model` switch rewrites the entry's last-used model (the host persists
  /// it with the usual config save).
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> recordCustomModel(String modelId) async {
    final active = activeCustomName;
    if (active != null) {
      config.customProviders?.updateModel(active, modelId);
    }
    // ALWAYS notify the host, not just with an active custom entry: the
    // host persists the live model id + baseUrl, and without this a
    // catalog-provider `/model` switch (active == null) would save nothing
    // — the next start restored the last provider switch's model instead
    // of the one the user picked.
    await config.onModelChanged?.call(agent.state.model);
  }

  /// The TUI provider picker (bare `/provider`): saved custom providers
  /// first, then the catalog presets, then the `+ Add provider` wizard
  /// entry last. A saved selection restores the entry's last-used model.
  /// The TUI provider picker (bare `/provider`): saved providers only,
  /// plus `+ Add provider` as the last entry. Selecting a saved provider
  /// opens its Edit/Delete sub-picker; selecting add opens the preset
  /// picker. No catalog presets shown — they are only reachable from the
  /// add flow.
  @internal
  void openProviderPicker() {
    final items = <MenuItem>[
      ..._savedProviderItems(),
      ...extProviderItems(),
      const MenuItem(
        key: 'add',
        label: '+ Add provider',
        description: 'openrouter, chatgpt, codemie, openai, ...',
      ),
    ];
    tuiController?.openPicker('provider', 'Providers', items);
  }

  /// The picker's saved-custom-provider entries (registry order), each
  /// marked `(current)` when it is the active one.
  Iterable<MenuItem> _savedProviderItems() {
    final registry = config.customProviders;
    if (registry == null) return const [];
    return [for (final entry in registry.entries) _savedProviderItem(entry)];
  }

  /// One picker entry for a saved custom provider, marked `(current)` when
  /// it is the active one.
  MenuItem _savedProviderItem(CustomProviderEntry entry) => MenuItem(
    key: 'saved:${entry.name}',
    label: entry.name,
    description:
        '${entry.baseUrl} · ${entry.modelId}'
        '${entry.name == activeCustomName ? ' (current)' : ''}',
  );

  /// `/provider [name] [baseUrl] [token] | custom` — shows the active
  /// provider, endpoint, and key status plus the supported catalog; switches
  /// the provider/endpoint at runtime; or starts the guided custom-provider
  /// setup (`custom`, see provider_flow.dart). A saved provider name
  /// (registry) restores its last-used model. Without an explicit token the
  /// key resolves from the provider's catalog env names; a custom endpoint
  /// may run keyless (local servers). The executable persists
  /// provider/model/baseUrl but never the key itself.
  @internal
  Future<void> handleProviderCommand(String rest) async {
    final args = rest
        .split(RegExp(r'\s+'))
        .where((part) => part.isNotEmpty)
        .toList();
    if (args.isEmpty) {
      _printProviderStatus();
      return;
    }
    if (_dispatchProviderSubcommand(args)) return;
    if (args.length > 3) {
      io.writeln('usage: /provider <name> [baseUrl] [token]');
      return;
    }
    // A saved custom provider name resolves before the catalog. Reserved
    // catalog names are enforced away from the registry (rejected at
    // `add` and the name prompts, dropped at load and merged writes —
    // #221/#706), so a saved name never shadows a catalog route; alias
    // spellings (`chatgpt.com`) resolve onto their canonical record.
    final saved = args.length == 1
        ? config.customProviders?.find(args[0])
        : null;
    if (saved != null) {
      try {
        await switchToSavedProvider(saved);
      } on Object catch (error) {
        io.writeln('provider switch failed: $error');
      }
      return;
    }
    // Extension flows (AC5): namespaced `ext:<name>:<id>` keys, checked
    // AFTER the saved lookup — core entries always win on bare ids (E10;
    // by construction a flow key never equals one).
    if (args.length == 1 && args.first.startsWith('ext:')) {
      startExtProviderFlow(args.first);
      return;
    }
    try {
      await _switchToCatalogProvider(args);
    } on Object catch (error) {
      io.writeln('provider switch failed: $error');
    }
  }

  /// Dispatches the subcommand forms of `/provider` (custom, openrouter
  /// oauth, chatgpt oauth, copilot connect, codemie sso, dial setup,
  /// export, import).
  /// Returns true when one handled it.
  bool _dispatchProviderSubcommand(List<String> args) {
    if (startAiinArg(args)) return true;
    if (_startCustomProviderArg(args)) return true;
    if (startOpenRouterArg(args)) return true;
    if (startChatGptOAuthArg(args)) return true;
    if (startCopilotArg(args)) return true;
    if (startCodeMieArg(args)) return true;
    if (_startDialSetupArg(args)) return true;
    if (_startKimiArg(args)) return true;
    if (startProviderExportArg(args)) return true;
    if (startProviderImportArg(args)) return true;
    return false;
  }

  /// The `/provider dial setup [baseUrl]` branch: the guided DIAL flow (the
  /// same one the `+ Add provider → DIAL` preset opens). Returns true when
  /// the command targeted the flow.
  bool _startDialSetupArg(List<String> args) {
    if (args.length < 2 || args[0] != dialDispatchHint || args[1] != 'setup') {
      return false;
    }
    if (args.length > 2) {
      io.writeln('usage: /provider dial setup');
      return true;
    }
    unawaited(startDialProviderSetup());
    return true;
  }

  /// The `/provider kimi` branch: switches to the catalog Kimi provider
  /// (Moonshot API). A saved custom provider named `kimi` from older builds
  /// is intentionally bypassed — the catalog entry has the correct endpoint
  /// and env-key name.
  bool _startKimiArg(List<String> args) {
    if (args.first != 'kimi') return false;
    if (args.length > 2) {
      io.writeln('usage: /provider kimi [baseUrl]');
      return true;
    }
    final baseUrl = args.length == 2 ? args[1] : null;
    unawaited(handleKimiCommand(baseUrl: baseUrl));
    return true;
  }

  /// The `/provider custom` branch of [handleProviderCommand]: starts the
  /// guided setup. Returns true when the command targeted the custom flow
  /// (handled — setup started or the usage error printed).
  bool _startCustomProviderArg(List<String> args) {
    if (args.first != 'custom') return false;
    if (args.length > 1) {
      io.writeln('usage: /provider custom');
      return true;
    }
    startProviderFlow();
    return true;
  }

  /// Saves a connected catalog provider (OAuth/SSO flows) as a registry
  /// entry, so it appears in the `/provider` picker and `/provider <name>`
  /// restores it. Idempotent — re-connect keeps the entry (and its model
  /// memory); the lookup is by base URL so a renamed entry is not
  /// duplicated. [name] is the display name chosen at connect time; without
  /// it the existing entry's name (else the endpoint host) is kept.
  /// Internal: shared across the agent_cli facade files.
  @internal
  void saveCatalogConnectEntry(ProviderSpec spec, {String? name}) {
    final registry = config.customProviders;
    if (registry == null) return;
    final existing = entryForBaseUrl(registry, spec.defaultBaseUrl);
    final entryName =
        name ?? existing?.name ?? codeMieHostName(spec.defaultBaseUrl);
    registry.add(
      CustomProviderEntry(
        name: entryName,
        apiType: spec.name,
        baseUrl: spec.defaultBaseUrl,
        modelId: existing?.modelId ?? agent.state.model.id,
        keyName: CustomProviderRegistry.keyNameFor(spec.defaultBaseUrl),
      ),
    );
    activeCustomName = entryName;
  }

  /// [providerStreamFunction] with the CLI's session id and — for the
  /// ChatGPT Codex provider — the credentials-persist callback wired. The
  /// DIAL kind additionally picks up the optional `DIAL_API_VERSION`
  /// environment value as its `api-version` query parameter and gates the
  /// manual cache markers on the endpoint-reported `features.cache` set
  /// (unknown models keep the optimistic marker + fallback).
  ///
  /// [providerName] keys the `providers:` `network:` proxy binding (issue
  /// #1921): a named block rides its proxy fail-closed, everything else
  /// stays byte-identical direct. REQUIRED: the caller states the binding
  /// identity explicitly — the active custom entry's name where the bind
  /// IS that entry, the catalog spec name for a catalog bind. A fallback
  /// to a process-global "active" name here keyed the gate on a STALE
  /// identity after custom→catalog switches and silently bypassed the
  /// gate (fail-open, PR #1927 round-2 review).
  ///
  /// G2 (gh-178): the result is wrapped in the request-build gate — see
  /// [gateCatalogStream] in `provider_model_coherence.dart`.
  @internal
  StreamFunction catalogStreamFunction(
    String kind,
    String key, {
    required String? providerName,
  }) {
    final inner =
        config.catalogStreamOverride?.call(kind, key) ??
        providerStreamFunction(
          kind,
          key,
          sessionId: () => session?.cachedId,
          dialApiVersion: kind == dialDispatchHint
              ? config.envVarValue?.call('DIAL_API_VERSION')
              : null,
          dialCacheMarkersSupported: kind == dialDispatchHint
              ? _dialCacheFlag
              : null,
          onChatGptCredentialsRefreshed: kind == 'chatgpt-codex'
              ? persistChatGptCredentials
              : null,
          httpClient: proxiedProviderClient(providerName),
        );
    return gateCatalogStream(inner);
  }

  /// The active model's manual-cache support for the dial adapter: true /
  /// false when the models fetch reported the flag, null while unknown.
  bool? get _dialCacheFlag {
    if (dialCacheModels.isEmpty) return null;
    return dialCacheModels.contains(agent.state.model.id);
  }

  /// The shared refusal wording for a provider id no enabled catalog entry
  /// names (issue #772): the enabled names, plus the kinds that add
  /// information (`chatgpt-codex`), so a kind-shaped typo is discoverable.
  /// One constant for the `/provider` and `/model` refusals.
  /// Internal: shared across the agent_cli facade files.
  @internal
  String unknownProviderMessage(String id) {
    final kinds = [
      for (final name in enabledProviderNames())
        if (canonicalProviderKind(name) != name) canonicalProviderKind(name),
    ];
    return 'unknown provider: $id — supported providers: '
        '${enabledProviderNames().join(', ')}'
        '${kinds.isEmpty ? '' : ' — kinds accepted too: ${kinds.join(', ')}'}';
  }

  /// The catalog-switch branch of [handleProviderCommand]: resolves the
  /// provider name against the catalog and switches with the optional
  /// endpoint/token args.
  Future<void> _switchToCatalogProvider(List<String> args) async {
    // Both identifiers route (issue #772): the friendly name (`chatgpt`)
    // and the adapter kind (`chatgpt-codex`) resolve to the same entry.
    // The switch is a user-facing surface — the FA_PROVIDERS build filter
    // still gates it (as the old catalogProvider lookup did).
    final spec = resolveCliProviderSpec(args[0], honorBuildFilter: true);
    if (spec == null) {
      io.writeln(unknownProviderMessage(args[0]));
      return;
    }
    activeCustomName = null;
    final baseUrl = args.length > 1 ? args[1] : spec.defaultBaseUrl;
    final token = args.length > 2 ? args[2] : null;
    await switchProvider(spec, baseUrl, agent.state.model.id, token: token);
  }

  /// The `preset:dial` guided setup: base URL (Enter applies the EPAM
  /// default) → DIAL API key (or DIAL_API_KEY from the environment) →
  /// deployment picked from `{baseUrl}/openai/models` (or typed manually).
  /// Switches to the dial provider with Api-Key auth; the key persists in
  /// the secure store under the endpoint-scoped name like every provider.
  /// The `preset:dial` / `/provider dial setup` guided flow: base URL (Enter
  /// applies the EPAM default) → DIAL API key (or DIAL_API_KEY from the
  /// environment) → deployment picked from `{baseUrl}/openai/models` (or
  /// typed manually). Switches to the dial provider with Api-Key auth; the
  /// key persists in the secure store under the endpoint-scoped name.
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> startDialProviderSetup() async {
    if (providerFlowActive) return;
    providerFlowActive = true;
    try {
      await _runDialProviderSetup();
    } finally {
      providerFlowActive = false;
      promptLineBuffer.clear();
    }
  }

  /// The dial setup steps (see [startDialProviderSetup] for the contract).
  /// Every `null` answer cancels the flow.
  Future<void> _runDialProviderSetup() async {
    final spec = providerCatalog['dial']!;
    final baseUrl = await _dialAskBaseUrl(spec);
    if (baseUrl == null) return io.writeln('dial setup cancelled');
    final key = await _dialAskKey(spec, baseUrl);
    if (key == null) return io.writeln('dial setup cancelled');
    final deployment = await _dialAskDeployment(baseUrl, key);
    if (deployment == null) return io.writeln('dial setup cancelled');
    final name = await _dialAskName(baseUrl);
    if (name == null) return io.writeln('dial setup cancelled');
    final keyName = _dialSaveRegistryEntry(baseUrl, key, deployment, name);
    await switchProvider(
      spec,
      baseUrl,
      deployment,
      token: key.isEmpty ? null : key,
      tokenKeyName: keyName,
    );
  }

  /// The provider-name step: typed value, else the endpoint host (the
  /// `/provider` picker label); null cancels. Kept unique vs other entries.
  Future<String?> _dialAskName(String baseUrl) =>
      askConnectProviderName(codeMieHostName(baseUrl), sameBaseUrl: baseUrl);

  /// The provider-name step shared by every add/connect flow that saves a
  /// registry entry (dial, kimi, OAuth/SSO connects): the typed value, else
  /// [fallback] (usually the endpoint host). A name already used by an entry
  /// on a DIFFERENT endpoint retries, and so does a name matching a CATALOG
  /// provider — `/provider kimi` & friends route to the catalog flow before
  /// the registry lookup, so such an entry would be unreachable.
  /// [allowClash] exempts individual clashes (Copilot re-auth: the entry it
  /// renews is its own clash — the plan isn't known at name time). Null
  /// only on cancel (Ctrl-C) — flows whose credentials are already minted
  /// (OAuth/SSO) substitute [fallback] instead of aborting.
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<String?> askConnectProviderName(
    String fallback, {
    String? sameBaseUrl,
    bool Function(CustomProviderEntry entry)? allowClash,
  }) async {
    final typed = await askLine('provider name [$fallback]: ');
    if (typed == null) return null;
    final name = typed.trim().isEmpty ? fallback : typed.trim();
    if (providerCatalog.containsKey(name.toLowerCase())) {
      io.writeln(
        '"$name" is a built-in provider name — /provider $name routes to it, '
        'pick another name',
      );
      return askConnectProviderName(
        fallback,
        sameBaseUrl: sameBaseUrl,
        allowClash: allowClash,
      );
    }
    if (!isUsableCustomProviderName(name)) {
      io.writeln(
        '"$name" is not a usable provider name — use letters, digits, '
        'and . _ + - @ :',
      );
      return askConnectProviderName(
        fallback,
        sameBaseUrl: sameBaseUrl,
        allowClash: allowClash,
      );
    }
    final clash = config.customProviders?.find(name);
    if (clash != null &&
        clash.baseUrl != sameBaseUrl &&
        !(allowClash != null && allowClash(clash))) {
      io.writeln('name "$name" is already used by ${clash.baseUrl} — retry');
      return askConnectProviderName(
        fallback,
        sameBaseUrl: sameBaseUrl,
        allowClash: allowClash,
      );
    }
    return name;
  }

  /// The first registry entry serving [baseUrl], or null. Base-URL lookups
  /// survive renames — a derived-name lookup would treat a renamed entry as
  /// absent and duplicate it on re-connect.
  /// Internal: shared across the agent_cli facade files.
  @internal
  CustomProviderEntry? entryForBaseUrl(
    CustomProviderRegistry registry,
    String baseUrl,
  ) {
    for (final entry in registry.entries) {
      if (entry.baseUrl == baseUrl) return entry;
    }
    return null;
  }

  /// The first registry entry whose name is an alias spelling of the
  /// canonical provider id [name] resolves to (#706 write-path alias
  /// resolution — `chatgpt` and `chatgpt.com` are one auth domain).
  /// Reserved-named ghosts (`chatgpt`) are skipped: they can never
  /// receive the login (the name prompt and `add` reject them) and the
  /// save path drops them — the domain's real record is the target.
  ///
  /// The match is constrained to the same auth domain ([apiType] /
  /// [baseUrl] of the flow landing on it): a same-NAMED entry on a
  /// different backend — e.g. a proxy named `chatgpt.com` because its
  /// host is — must not receive this login. Landing in place would
  /// overwrite its key slot with the OAuth blob while it keeps its own
  /// dialect and endpoint, bricking the entry. Either the adapter
  /// dialect matches (the entry was minted by this backend's flow, its
  /// base URL may be a legacy spelling — landing is the point) or the
  /// endpoint is the flow's own default base URL. An entry matching
  /// neither is a different domain despite the name: no match, and the
  /// flow mints a fresh record instead.
  /// Internal: shared across the agent_cli facade files.
  @internal
  CustomProviderEntry? entryForCanonicalName(
    CustomProviderRegistry registry,
    String name, {
    required String apiType,
    required String baseUrl,
  }) {
    for (final entry in registry.entries) {
      if (isReservedCustomProviderName(entry.name)) continue;
      if (canonicalProviderName(entry.name) != canonicalProviderName(name)) {
        continue;
      }
      if (entry.apiType == apiType || entry.baseUrl == baseUrl) return entry;
    }
    return null;
  }

  /// The base-URL step: typed value or the spec default; null cancels.
  Future<String?> _dialAskBaseUrl(ProviderSpec spec) async {
    final typed = await askLine('base URL [${spec.defaultBaseUrl}]: ');
    if (typed == null) return null;
    return typed.trim().isEmpty ? spec.defaultBaseUrl : typed.trim();
  }

  /// The API-key step: typed value, else the env/keystore resolution (may
  /// be empty — a keyless switch); null cancels.
  Future<String?> _dialAskKey(ProviderSpec spec, String baseUrl) async {
    final typed = await askLine('DIAL API key: ', secret: true);
    if (typed == null) return null;
    final key = typed.trim();
    if (key.isNotEmpty) return key;
    final envKey = providerKeyFor(spec, baseUrl) ?? '';
    if (envKey.isEmpty) {
      io.writeln('no key given and DIAL_API_KEY is not set — keyless switch');
    }
    return envKey;
  }

  /// The deployment step: picked from `{baseUrl}/openai/models` when the
  /// endpoint answers, typed manually otherwise; null cancels.
  Future<String?> _dialAskDeployment(String baseUrl, String key) async {
    List<String> deployments = const [];
    try {
      // Pure test seam: production passes null → fetchDialModels creates
      // its own live client (byte-identical legacy behavior); tests inject
      // modelsHttpClient so the DIAL setup stays off the network. The
      // proxy-gate routing for this path is tracked in #2452.
      deployments = await fetchDialModels(
        baseUrl,
        key,
        client: config.modelsHttpClient,
      );
    } on Object {
      // Dead endpoint / bad key — the user can still type a deployment.
    }
    String? modelId;
    if (deployments.isNotEmpty) {
      modelId = await pickOption('DIAL deployment', [
        for (final id in deployments)
          (id, id, 'deployment ${_dialDeploymentLabel(id)}'),
      ]);
    }
    modelId ??= await askLine('deployment (model id): ');
    final trimmed = modelId?.trim();
    return trimmed == null || trimmed.isEmpty ? null : trimmed;
  }

  /// Saves the dial org as a registry entry so it shows in the /provider
  /// picker and survives restarts (re-running setup just updates the model).
  /// A custom (non-derived) name scopes the store key — two dial orgs
  /// share one host otherwise and the second key would overwrite the
  /// first's slot. Returns the entry's key name (null when keyless) so the
  /// caller stores the typed key under the SAME slot the entry references.
  String? _dialSaveRegistryEntry(
    String baseUrl,
    String key,
    String deployment,
    String name,
  ) {
    final registry = config.customProviders;
    // The host-derived name (no dedupe suffix) keeps the endpoint-scoped
    // key slot; a custom name scopes it so two orgs on one host keep
    // separate keys.
    final derived = name == codeMieHostName(baseUrl);
    final keyName = key.isEmpty
        ? null
        : CustomProviderRegistry.keyNameFor(
            baseUrl,
            providerName: derived ? null : name,
          );
    if (registry != null) {
      registry.add(
        CustomProviderEntry(
          name: name,
          apiType: dialDispatchHint,
          baseUrl: baseUrl,
          modelId: deployment,
          keyName: keyName,
        ),
      );
      activeCustomName = name;
      io.writeln('saved provider $name (listed in /provider)');
    }
    return keyName;
  }

  /// Whether [dot] (an `id.indexOf('.')` result) splits an id of [length]
  /// into a usable `<head>.<tail>` pair: the dot is neither leading nor
  /// trailing.
  bool _dialDotSplits(int dot, int length) => dot > 0 && dot < length - 1;

  /// Short human label for a deployment id in the picker descriptions.
  String _dialDeploymentLabel(String id) {
    final dot = id.indexOf('.');
    return _dialDotSplits(dot, id.length) ? id.substring(0, dot) : id;
  }

  /// Applies a provider/endpoint switch: rebuilds the model and stream
  /// (roles mode pins the default chain instead), records the change, and
  /// prints the confirmation. [modelId] replaces the active id (the typed
  /// command keeps it, the custom flow lets the user pick); [token] is an
  /// explicit session key — persisted to the secure store under
  /// [tokenKeyName] (default: the spec's primary env name), never to the
  /// config file. Without [token] the key resolves from the provider's
  /// catalog env names.
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> switchProvider(
    ProviderSpec spec,
    String baseUrl,
    String modelId, {
    String? token,
    String? tokenKeyName,
    String? authHeader,
    String? project,
    String? customName,
    bool keyless = false,
  }) async {
    // gh-2661 (AC4): a switch never lands under a streaming run — the
    // still-streaming OLD provider would keep appending events after the
    // new identity's model_change record (the zombie the card forbids).
    // The line-mode convention is startRun's busy note: wait out the run.
    if (isBusy) {
      io.writeln(
        'a run is already streaming — wait for it to settle (or Ctrl+C '
        'to stop it), then retry',
      );
      return;
    }
    try {
      // The switch WRITES the pin: entry.name for a saved-custom switch,
      // null for a catalog switch. Session records below carry the pin
      // this switch establishes (gh-1000 AC1).
      activeCustomName = customName;
      final modelLine = modelId == agent.state.model.id
          ? '  model unchanged: $modelId — use /model to change'
          : '  model: $modelId';
      final rolesResolver = config.modelRolesResolver;
      if (rolesResolver != null) {
        await _switchProviderRoles(
          spec,
          rolesResolver,
          baseUrl: baseUrl,
          modelId: modelId,
          modelLine: modelLine,
          token: token,
          tokenKeyName: tokenKeyName,
          authHeader: authHeader,
          project: project,
          customName: customName,
          keyless: keyless,
        );
        return;
      }
      await _switchProviderDirect(
        spec,
        baseUrl: baseUrl,
        modelId: modelId,
        modelLine: modelLine,
        token: token,
        tokenKeyName: tokenKeyName,
        authHeader: authHeader,
        project: project,
        customName: customName,
      );
    } on ConfigException catch (error) {
      io.writeln('cannot switch provider: ${error.message}');
    } on Object catch (error) {
      io.writeln('provider switch failed: $error');
    }
  }

  /// Roles-mode `/provider` switch: pin the default role to the new
  /// provider/endpoint (a single-entry chain for this session), mirroring
  /// `/model <id>`. Returns without switching when the new pin fails to
  /// resolve — the previous chain is restored first (gh-2660 AC3).
  Future<void> _switchProviderRoles(
    ProviderSpec spec,
    ModelRolesResolver rolesResolver, {
    required String baseUrl,
    required String modelId,
    required String modelLine,
    required String? token,
    required String? tokenKeyName,
    required String? authHeader,
    required String? project,
    required String? customName,
    required bool keyless,
  }) async {
    // Roles mode: pin the default role to the new provider/endpoint (a
    // single-entry chain for this session), mirroring `/model <id>`.
    // The key name MUST survive the pin: a typed key is persisted to the
    // secure store under it; without a token the existing chain entry's /
    // registry entry's keyName carries over — otherwise the pin silently
    // drops the scoped key and the next turn reads the (stale) catalog
    // env name instead ("the provider key reset itself").
    // CC extraction (CRAP gate): the intent rule and the key-name
    // preservation live in [_rolesKeylessPin] / [_rolesPinnedKeyName].
    final keylessPin = _rolesKeylessPin(
      spec,
      baseUrl,
      token: token,
      tokenKeyName: tokenKeyName,
      keyless: keyless,
    );
    final pinnedKeyName = _rolesPinnedKeyName(
      spec,
      baseUrl: baseUrl,
      token: token,
      tokenKeyName: tokenKeyName,
      keylessPin: keylessPin,
    );
    if (token != null) {
      await storeProviderToken(spec, baseUrl, token, keyName: pinnedKeyName);
      rolesResolver.addSecret(pinnedKeyName!, token);
    } else {
      // No fresh token: seed the resolver with the entry key name's
      // env ring (FA_KEY_COPILOT_<NAME> + _2, …) so the pinned chain
      // resolves (and rotates) without a secure store.
      seedEnvKeyStack(rolesResolver, pinnedKeyName);
    }
    // Keep the session key field pointing at THIS endpoint's key (the
    // non-roles branch below does the same): a roles-mode `/model`
    // switch re-seeds the pinned chain from `apiKey` as "the session's
    // live key material", so the stale startup key (resolved for a
    // different profile's endpoint) would otherwise clobber this
    // switch's key on the next model pick. A keyless pin forces the
    // EMPTY session key — the stale key of the previous provider must
    // never ride a later re-pin.
    apiKey = keylessPin ? '' : (token ?? providerKeyFor(spec, baseUrl) ?? '');
    // gh-2661 (mechanism A): the pin is an explicit selection — resolve it
    // BEFORE any mutation. setRoleChainAtomically preflights the proposed
    // chain against a throwaway skip list, so a failed pin leaves the
    // previous binding the live resolution everywhere (config, pins,
    // wrappers) — no rollback dance. setDefaultChain would have mutated
    // first and let applyToAgent throw afterwards; a chain left pointing
    // at the failed entry would persist the broken pin for the next boot.
    try {
      rolesResolver.setRoleChainAtomically([
        ModelRef(
          // gh-2602: a Copilot credential (host or key slot) under a
          // non-copilot kind cannot authenticate — the written chain
          // carries the credential's kind; every other pair keeps
          // spec.name byte-identical.
          provider: copilotChainProviderKind(
            spec.name,
            baseUrl: baseUrl,
            apiKeyName: pinnedKeyName,
          ),
          modelId: modelId,
          baseUrl: baseUrl,
          apiKeyName: pinnedKeyName,
          // gh-2660: the keyless pin carries NO key name — the resolver
          // serves the empty credential without probing any secret.
          keyless: keylessPin,
          authHeader: authHeader,
          // The chain serves from the pin: the CodeMie project must
          // ride it or the pin bills the DEFAULT project (issue
          // #1941).
          project: project,
        ),
      ]);
      rolesResolver.applyToAgent(agent);
    } on ConfigException catch (error) {
      // gh-2661 (AC1): one actionable error naming the SELECTED and
      // the STILL-ACTIVE identity — the retained old binding must
      // never masquerade as the failed pick.
      final active = agent.state.model;
      io.writeln(
        'cannot switch provider: ${error.message} — '
        'still active: ${active.provider}/${active.id}',
      );
      return;
    }
    streamFunction = agent.streamFunction;
    // The cached model list belongs to the previous provider/endpoint.
    modelCache = const [];
    modelContextWindows = const {};
    modelMaxTokens = const {};
    modelInputModalities = const {};
    lastModelList = null;
    await session?.appendModelChange(
      provider: spec.name,
      modelId: modelId,
      // A LIVE switch records the pin too: the session's own last
      // model_change must re-bind to THIS entry on restore — the shared
      // per-folder state alone cannot survive an interleaved switch to
      // a twin account (gh-1000 AC1, round-3 review).
      baseUrl: baseUrl,
      // The record carries the pin THIS switch establishes — a live
      // custom switch must re-bind to the switched-to entry on
      // restore (gh-1000 AC1); a catalog switch records null (unpin).
      customProvider: customName,
    );
    io.writeln('switched provider to ${spec.name} (endpoint: $baseUrl)');
    io.writeln(modelLine);
    printRoleModelsNote();
    await config.onModelChanged?.call(agent.state.model);
    return;
  }

  /// The gh-2660 keyless-intent rule for a roles-mode `/provider` pin.
  // gh-2660: explicit keyless intent. A custom endpoint selected
  // with no credential pins the EMPTY credential: no secret name is
  // probed, no env ring is seeded, and a stale value under the
  // endpoint's deterministic slot is never read (a fake token must
  // not be the difference between a valid keyless connection and a
  // failed switch). A saved entry's `keyless` marker is the
  // deliberate choice and WINS UNCONDITIONALLY — including on the
  // hosted default endpoint (review rework: the default-endpoint
  // guard applies to INFERENCE only, never to a recorded intent).
  // Without the marker the intent is inferred only when NO key
  // material resolves for the endpoint and no scoped name is known,
  // never on a hosted catalog default — their missing-key refusal
  // stays loud. A freshly TYPED token is the user naming a key
  // right now — it overrides a stored marker (deliberate named
  // credentials are never stripped).
  bool _rolesKeylessPin(
    ProviderSpec spec,
    String baseUrl, {
    required String? token,
    required String? tokenKeyName,
    required bool keyless,
  }) =>
      token == null &&
      (keyless ||
          (baseUrl != spec.defaultBaseUrl &&
              tokenKeyName == null &&
              rolesKeyNameFor(spec.name, baseUrl) == null &&
              (providerKeyFor(spec, baseUrl) ?? '').isEmpty));

  /// The pinned chain's credential name: null on a keyless pin; a typed
  /// key is persisted under the preserved (or freshly scoped) name; an
  /// untyped pin carries the existing chain/entry name forward (gh-1000
  /// "the provider key reset itself").
  String? _rolesPinnedKeyName(
    ProviderSpec spec, {
    required String baseUrl,
    required String? token,
    required String? tokenKeyName,
    required bool keylessPin,
  }) {
    if (keylessPin) return null;
    final preservedName = tokenKeyName ?? rolesKeyNameFor(spec.name, baseUrl);
    return token != null
        ? (preservedName ?? CustomProviderRegistry.keyNameFor(baseUrl))
        : preservedName;
  }

  /// Non-roles `/provider` switch: rebuild the direct session model and
  /// key material for the new provider/endpoint.
  Future<void> _switchProviderDirect(
    ProviderSpec spec, {
    required String baseUrl,
    required String modelId,
    required String modelLine,
    required String? token,
    required String? tokenKeyName,
    required String? authHeader,
    required String? project,
    required String? customName,
  }) async {
    final key = token ?? providerKeyFor(spec, baseUrl) ?? '';
    providerKind = spec.kind;
    apiKey = key;
    explicitToken = token != null;
    streamFunction = catalogStreamFunction(
      spec.kind,
      key,
      providerName: customName ?? spec.name,
    );
    agent.streamFunction = streamFunction;
    // The cached model list belongs to the previous provider/endpoint —
    // clear BEFORE the build so the rebuilt model's input modalities are
    // derived from THIS endpoint (the refresh below re-reports them; the
    // previous provider's verdict must never ride the switch, gh-2466
    // review: the modalities cache is cleared alongside its siblings).
    modelCache = const [];
    modelContextWindows = const {};
    modelMaxTokens = const {};
    modelInputModalities = const {};
    lastModelList = null;
    final builtModel = buildCatalogModel(spec.name, modelId, baseUrl: baseUrl);
    agent.state.model = Model(
      id: builtModel.id,
      name: builtModel.name,
      api: builtModel.api,
      provider: builtModel.provider,
      baseUrl: builtModel.baseUrl,
      reasoning: builtModel.reasoning,
      // The catalog default claims ['text', 'image'] for every model of the
      // provider — the shared heuristic is more accurate per id.
      input: switchInputModalities(modelId),
      cost: builtModel.cost,
      contextWindow: builtModel.contextWindow,
      maxTokens: builtModel.maxTokens,
      // The selected CodeMie project rides the rebuilt model (issue
      // #1941): a switch without it silently re-attributes every
      // request to the user's DEFAULT project.
      headers: {...?builtModel.headers, codeMieProjectHeader: ?project},
      compat: builtModel.compat,
      authHeader: authHeader,
      maxImages: builtModel.maxImages,
    );
    unawaited(refreshModelCache());
    await session?.appendModelChange(
      provider: spec.name,
      modelId: modelId,
      // A LIVE switch records the pin this switch establishes (gh-1000
      // AC1, round-3 review): the entry name for a custom switch, null
      // (unpin) for a catalog one.
      baseUrl: baseUrl,
      customProvider: customName,
    );
    var keyLine = providerKeyLine(spec, baseUrl, explicit: token != null);
    if (token != null) {
      final savedTo = await storeProviderToken(
        spec,
        baseUrl,
        token,
        keyName: tokenKeyName,
      );
      if (savedTo != null) {
        final storeName =
            tokenKeyName ?? CustomProviderRegistry.keyNameFor(baseUrl);
        keyLine =
            'key: provided (saved to $savedTo; '
            'remove with /key delete $storeName)';
      }
    }
    io.writeln('switched provider to ${spec.name} (${spec.api})');
    io.writeln('  endpoint: $baseUrl');
    io.writeln('  $keyLine');
    io.writeln(modelLine);
    printRoleModelsNote();
    await config.onProviderChanged?.call(providerKind, apiKey);
    unawaited(AgentCliTools(this).rebuildToolAvailability());
  }

  static final _keyNamePattern = RegExp(r'^[A-Za-z0-9_]+$');

  /// `/key [set <NAME> <value> | delete <NAME>]` — manages API keys in the
  /// platform secure store (macOS Keychain, Secret Service, Windows
  /// Credential Locker). Bare `/key` lists, per known key name, where the
  /// active value comes from (env, keychain, or not set) — never values.
  @internal
  Future<void> handleKeyCommand(String rest) async {
    final args = rest
        .split(RegExp(r'\s+'))
        .where((part) => part.isNotEmpty)
        .toList();
    if (args.isEmpty) {
      _printKeyStatus();
      return;
    }
    switch (args.first) {
      case 'set':
        await _handleKeySet(args);
      case 'delete':
        await _handleKeyDelete(args);
      default:
        io.writeln('usage: /key [set <NAME> <value> | delete <NAME>]');
    }
  }

  /// `/key delete <NAME>`: validates the name and removes it from the
  /// secure store.
  Future<void> _handleKeyDelete(List<String> args) async {
    final keys = config.secureKeys;
    if (args.length != 2) {
      io.writeln('usage: /key delete <NAME>');
      return;
    }
    if (!_keyNamePattern.hasMatch(args[1])) {
      io.writeln('invalid key name: ${args[1]} (use [A-Za-z0-9_]+)');
      return;
    }
    if (keys == null || !keys.available) {
      io.writeln('secure storage unavailable on this host');
      return;
    }
    await keys.delete(args[1]);
    io.writeln('removed ${args[1]} from ${keys.label}');
  }

  /// `/key set <NAME> [<value>]`: validates the name, writes the value to
  /// the secure store, and picks the key up immediately when it serves the
  /// active provider (roles mode applies it on the next start). The explicit
  /// 3-arg form (`/key set NAME value`) takes the value verbatim from the
  /// command line (scriptable, visible in scrollback); with fewer args the
  /// value is prompted — through the TUI prompt zone (masked) when available,
  /// or a plain line prompt otherwise.
  Future<void> _handleKeySet(List<String> args) async {
    if (args.length == 3) return _handleKeySet3Arg(args);
    if (args.length > 3) {
      io.writeln('usage: /key set <NAME> [<value>]');
      return;
    }
    final name = args.length == 2 ? args[1] : null;
    final tui = tuiController;
    if (useTui && tui != null) {
      await _handleKeySetInteractive(tui: tui, name: name);
      return;
    }
    await _handleKeySetLineMode(name);
  }

  /// The scriptable 3-arg form: `/key set NAME value` (value verbatim).
  Future<void> _handleKeySet3Arg(List<String> args) async {
    final keys = config.secureKeys;
    final storeAvailable = keys != null && keys.available;
    if (!_keyNamePattern.hasMatch(args[1])) {
      io.writeln('invalid key name: ${args[1]} (use [A-Za-z0-9_]+)');
      return;
    }
    if (!storeAvailable) {
      io.writeln(
        'secure storage unavailable on this host — '
        'set ${args[1]} in the environment instead',
      );
      return;
    }
    if (!await keys.save(args[1], args[2])) {
      io.writeln(
        'could not save ${args[1]} to ${keys.label}: the write failed '
        '(locked or managed keychain?) — '
        'set ${args[1]} in the environment instead',
      );
      return;
    }
    config.onSecretStored?.call(args[1], args[2]);
    io.writeln('saved ${args[1]} to ${keys.label}');
    // When the stored key serves the active provider, pick it up
    // immediately. Roles mode resolves keys from the resolver's startup
    // snapshot, so there it takes effect on the next start.
    _applySavedKeyToActiveProvider(args[1], args[2]);
  }

  /// The line-mode branch of [_handleKeySet]: prompts for the value via
  /// a fire-and-forget flow so the REPL keeps reading lines.
  Future<void> _handleKeySetLineMode(String? name) async {
    final keys = config.secureKeys;
    if (name == null) return io.writeln('usage: /key set <NAME> [<value>]');
    if (!_keyNamePattern.hasMatch(name)) {
      return io.writeln('invalid key name: $name (use [A-Za-z0-9_]+)');
    }
    if (keys == null || !keys.available) {
      return io.writeln(
        'secure storage unavailable on this host — '
        'set $name in the environment instead',
      );
    }
    providerFlowActive = true;
    unawaited(_promptAndSaveKey(keys, name));
  }

  /// The line-mode value prompt + store write behind `/key set` (runs after
  /// the command handler returns; resets the flow gate in `finally`).
  Future<void> _promptAndSaveKey(SecureKeyCache keys, String name) async {
    try {
      final value = await promptLine('value for $name: ');
      if (value == null || value.isEmpty) {
        return io.writeln('cancelled');
      }
      if (!await keys.save(name, value)) {
        return io.writeln(
          'could not save $name to ${keys.label}: the write failed '
          '(locked or managed keychain?) — '
          'set $name in the environment instead',
        );
      }
      config.onSecretStored?.call(name, value);
      io.writeln('saved $name to ${keys.label}');
      _applySavedKeyToActiveProvider(name, value);
    } finally {
      providerFlowActive = false;
      promptLineBuffer.clear();
    }
  }

  /// The TUI interactive variant of [_handleKeySet]: prompts for the key
  /// name (when [name] is null) and a masked value through the TUI prompt
  /// zone, then saves. Cancelling either prompt (Esc) aborts silently.
  Future<void> _handleKeySetInteractive({
    required FaTuiController tui,
    String? name,
  }) => _interactiveKeySetOrReport(name, tui);

  /// The secure key store when usable on this host (present and
  /// available), else null.
  SecureKeyCache? get _usableSecureKeys =>
      config.secureKeys?.available == true ? config.secureKeys : null;

  Future<void> _interactiveKeySetOrReport(
    String? name,
    FaTuiController tui,
  ) async {
    final keys = _usableSecureKeys;
    if (keys == null) {
      io.writeln('secure storage unavailable on this host');
      return;
    }
    await interactiveKeySet(
      name: name,
      keys: keys,
      onSecretStored: config.onSecretStored,
      prompt: (spec) => openHerdrPrompt(tui, spec),
      onResult: io.writeln,
      onSaved: _applySavedKeyToActiveProvider,
    );
  }

  /// The tail of [_handleKeySet]: picks the freshly saved key up
  /// immediately when it serves the active provider (roles mode applies it
  /// on the next start).
  void _applySavedKeyToActiveProvider(String name, String value) {
    // providerKind is the adapter KIND (`chatgpt-codex`) — the seam
    // resolves both identifiers (issue #772).
    final spec = resolveCliProviderSpec(providerKind);
    if (config.modelRolesResolver != null) {
      io.writeln('  takes effect on the next start (roles mode)');
    } else if (spec != null && spec.apiKeyEnvNames.contains(name)) {
      apiKey = value;
      explicitToken = false;
      streamFunction = catalogStreamFunction(
        spec.kind,
        value,
        // The ACTIVE identity binds the gate: the custom entry when one
        // is pinned, else the catalog spec.
        providerName: activeCustomName ?? spec.name,
      );
      agent.streamFunction = streamFunction;
      io.writeln('  active provider key updated');
    }
  }

  /// Bare `/key`: for every known key name (the provider catalog's env names
  /// plus names present in the secure-store snapshot), where the active
  /// value comes from — `env`, the store label, or `not set`.
  void _printKeyStatus() {
    final keys = config.secureKeys;
    final names = <String>{
      for (final spec in providerCatalog.values) ...spec.apiKeyEnvNames,
      ...?keys?.names,
    }.toList()..sort();
    for (final name in names) {
      final inEnv = config.envVarIsSet?.call(name) ?? false;
      final inStore = keys != null && keys.read(name) != null;
      final source = inEnv
          ? 'env'
          : inStore
          ? keys.label ?? 'keychain'
          : 'not set';
      io.writeln('  $name: $source');
    }
    if (keys == null || !keys.available) {
      io.writeln(
        'secure storage unavailable on this host — keys resolve from the '
        'environment only',
      );
    } else {
      io.writeln(
        'secure storage: ${keys.label} '
        '(/key set <NAME> <value>, /key delete <NAME>)',
      );
    }
    // gh-1059 review: save degradations can only happen AFTER boot (every
    // `keys.save()` call site is interactive), so the boot summary can
    // never see them — the status print is where they are live.
    if (keys != null && keys.saveFailures > 0) {
      final last = keys.lastSaveError;
      io.writeln(
        'warning: ${keys.saveFailures} secure-store save(s) degraded to '
        'session-only${last == null ? '' : ' ($last)'} — re-enter the keys '
        'once the store is writable',
      );
    }
  }

  /// Bare `/provider` in line mode: the active provider/endpoint/key status
  /// plus saved custom providers and the catalog with default endpoints.
  void _printProviderStatus() {
    final model = agent.state.model;
    io.writeln('provider: ${model.provider} (${model.api})');
    io.writeln('  endpoint: ${model.baseUrl}');
    final keyStatus = keyStatusView.keyStatusLine(model);
    if (keyStatus != null) io.writeln('  $keyStatus');
    _printSavedProviders();
    printExtProviders();
    io.writeln('supported providers:');
    for (final spec in enabledProviders()) {
      io.writeln('  ${spec.name} — ${spec.defaultBaseUrl}');
    }
    io.writeln(
      'use /provider <name> [baseUrl] [token] to switch, '
      'or /provider custom for a guided setup',
    );
  }

  /// The saved-custom-provider section of [_printProviderStatus], each
  /// entry marked `(current)` when active. Nothing prints without entries.
  void _printSavedProviders() {
    final registry = config.customProviders;
    if (registry == null || registry.entries.isEmpty) return;
    io.writeln('saved providers:');
    for (final entry in registry.entries) {
      final current = entry.name == activeCustomName ? ' (current)' : '';
      io.writeln(
        '  ${entry.name} — ${entry.baseUrl} · ${entry.modelId}$current',
      );
    }
  }

  /// Resolves the API key for [spec] at [baseUrl]. For the spec's DEFAULT
  /// hosted endpoint: env value → host-scoped store key → a saved registry
  /// entry's name-scoped key for the same endpoint (multi-account — the
  /// startup resolution in bin/fah.dart uses the same order) → legacy
  /// env-name store key. For ANY OTHER endpoint: only the
  /// endpoint-scoped store keys (the active custom entry's key name, then
  /// the host-scoped one) — the spec's env names (`OPENROUTER_API_KEY` &
  /// friends) describe the default endpoint and must never hijack a custom
  /// one (the user's OpenRouter key silently serving api.aiin.by).
  @internal
  String? providerKeyFor(ProviderSpec spec, String baseUrl) {
    if (baseUrl == spec.defaultBaseUrl) {
      return _defaultEndpointKey(spec, baseUrl);
    }
    return _customEndpointKey(baseUrl);
  }

  /// Key resolution for the spec's DEFAULT hosted endpoint: env value →
  /// host-scoped store key → registry-entry name-scoped key → legacy
  /// env-name store key (documented order).
  String? _defaultEndpointKey(ProviderSpec spec, String baseUrl) {
    final env = envKeyEntry(spec);
    if (env != null) {
      final (_, envValue) = env;
      return envValue;
    }
    final keys = config.secureKeys;
    if (keys == null) return null;
    return _storedDefaultEndpointKey(spec, baseUrl, keys);
  }

  /// The first catalog env name holding a genuine environment value (one
  /// that differs from the store's entry, so it came from the actual
  /// environment) as a (name, value) pair, or null.
  /// Internal: shared across the agent_cli facade files.
  @internal
  StringStringPair? envKeyEntry(ProviderSpec spec) {
    final read = config.envVarValue;
    final keys = config.secureKeys;
    for (final name in spec.apiKeyEnvNames) {
      final value = read?.call(name);
      if (value != null && value.isNotEmpty && value != keys?.read(name)) {
        return (name, value);
      }
    }
    return null;
  }

  /// The stored key for the spec's default endpoint: the endpoint-scoped
  /// entry (`FA_KEY_<HOST>`), then a saved registry entry's name-scoped key
  /// for the same endpoint, then the legacy env-name entries.
  String? _storedDefaultEndpointKey(
    ProviderSpec spec,
    String baseUrl,
    SecureKeyCache keys,
  ) {
    final scoped = keys.read(CustomProviderRegistry.keyNameFor(baseUrl));
    if (scoped != null && scoped.isNotEmpty) return scoped;
    final entryKeyName = _registryEntryKeyName(baseUrl, keys);
    if (entryKeyName != null) return keys.read(entryKeyName);
    for (final name in spec.apiKeyEnvNames) {
      final value = keys.read(name);
      if (value != null && value.isNotEmpty) return value;
    }
    return null;
  }

  /// The store key name of a saved registry entry serving [baseUrl] whose
  /// slot actually holds a value, or null. A second account's name-scoped
  /// key (`FA_KEY_API_KIMI_COM_WORK`) must resolve for the plain catalog
  /// switch too — otherwise every `/provider kimi` re-prompts for a key the
  /// named entry already saved (startup resolution in bin/fah.dart has the
  /// same fallback, right after the host-scoped slot).
  String? _registryEntryKeyName(String baseUrl, SecureKeyCache keys) {
    final registry = config.customProviders;
    if (registry == null) return null;
    for (final entry in registry.entries) {
      if (entry.baseUrl != baseUrl) continue;
      final keyName = entry.keyName;
      if (keyName != null && _nonEmptyStoredKey(keys, keyName) != null) {
        return keyName;
      }
    }
    return null;
  }

  /// Key resolution for ANY OTHER endpoint: the active custom entry's own
  /// key name (its env ring FIRST — `FA_KEY_COPILOT_<NAME>` + `_2`… works
  /// in CI without a secure store — then the store slot), then the
  /// host-scoped store key. The spec's env names (`OPENROUTER_API_KEY` &
  /// friends) describe the default endpoint and must never hijack a custom
  /// one (the user's OpenRouter key silently serving api.aiin.by).
  String? _customEndpointKey(String baseUrl) {
    final entryKey = keyStatusView.activeCustomKeyName();
    if (entryKey != null) {
      final envStack = envKeyStackFor(entryKey);
      if (envStack.isNotEmpty) return envStack.first.value;
      final keys = config.secureKeys;
      if (keys != null) {
        final entryValue = _nonEmptyStoredKey(keys, entryKey);
        if (entryValue != null) return entryValue;
      }
    }
    final keys = config.secureKeys;
    if (keys == null) return null;
    return _nonEmptyStoredKey(keys, CustomProviderRegistry.keyNameFor(baseUrl));
  }

  /// The stored value for [name] when it is set and non-empty, else null.
  String? _nonEmptyStoredKey(SecureKeyCache keys, String name) {
    final value = keys.read(name);
    if (value == null || value.isEmpty) return null;
    return value;
  }

  /// The `/provider` confirmation's key line: the source of the resolved
  /// key (env var name, endpoint-scoped or legacy store entry, or
  /// "provided" for an explicit token — never the value), a keyless note
  /// for a custom endpoint (local servers may legitimately run without a
  /// key), or a warning when a hosted endpoint has no key.
  /// Internal: shared across the agent_cli facade files.
  @internal
  String providerKeyLine(
    ProviderSpec spec,
    String baseUrl, {
    required bool explicit,
  }) {
    if (explicit) return 'key: provided';
    if (baseUrl == spec.defaultBaseUrl) {
      return _defaultEndpointKeyLine(spec, baseUrl);
    }
    return _customEndpointKeyLine(baseUrl);
  }

  /// The default-endpoint branch of [providerKeyLine]: env var name →
  /// endpoint-scoped store entry → a registry entry's name-scoped slot →
  /// legacy env-name store entry, else a warning that the hosted endpoint
  /// has no key.
  String _defaultEndpointKeyLine(ProviderSpec spec, String baseUrl) {
    final keys = config.secureKeys;
    final env = envKeyEntry(spec);
    if (env != null) {
      final (envName, _) = env;
      return 'key: $envName';
    }
    if (keys != null) {
      final scopedName = CustomProviderRegistry.keyNameFor(baseUrl);
      if (keys.read(scopedName) != null) {
        return 'key: $scopedName (${keys.label ?? 'secure store'})';
      }
      final entryKeyName = _registryEntryKeyName(baseUrl, keys);
      if (entryKeyName != null) {
        return 'key: $entryKeyName (${keys.label ?? 'secure store'})';
      }
      final legacyName = _legacyStoredKeyName(spec, keys);
      if (legacyName != null) {
        return 'key: $legacyName (${keys.label ?? 'secure store'})';
      }
    }
    return 'key: no key found (want ${spec.apiKeyEnvNames.first})';
  }

  /// The first catalog env name present in the secure store (a legacy
  /// env-name entry), or null.
  String? _legacyStoredKeyName(ProviderSpec spec, SecureKeyCache keys) {
    for (final name in spec.apiKeyEnvNames) {
      if (keys.read(name) != null) return name;
    }
    return null;
  }

  /// The custom-endpoint branch of [providerKeyLine]: a custom endpoint
  /// never shows the spec's env names as its key (see [providerKeyFor]) —
  /// only the endpoint-scoped store keys count; a keyless note otherwise
  /// (local servers may legitimately run without a key).
  String _customEndpointKeyLine(String baseUrl) {
    final keys = config.secureKeys;
    if (keys == null) return 'key: none (keyless endpoint)';
    final hit = _activeCustomKeyEntry(keys) ?? _scopedKeyEntry(keys, baseUrl);
    if (hit == null) return 'key: none (keyless endpoint)';
    return 'key: $hit (${keys.label ?? 'secure store'})';
  }

  /// The active saved entry's key name when the store holds it, else null.
  String? _activeCustomKeyEntry(SecureKeyCache keys) {
    final entryKey = keyStatusView.activeCustomKeyName();
    if (entryKey != null && keys.read(entryKey) != null) return entryKey;
    return null;
  }

  /// The endpoint-scoped `FA_KEY_<HOST>` name when the store holds it.
  String? _scopedKeyEntry(SecureKeyCache keys, String baseUrl) {
    final scopedName = CustomProviderRegistry.keyNameFor(baseUrl);
    return keys.read(scopedName) != null ? scopedName : null;
  }
}
