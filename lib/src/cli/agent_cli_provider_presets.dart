/// Provider-preset helpers for [AgentCli]: the "Add provider" picker and the
/// catalog-specific setup flows it launches. Split into its own library so
/// the main class stays under the line-count limit — a facade library
/// importing `agent_cli.dart`, so the extension reaches the class's
/// public/@internal surface with no other change.
/// Internal: shared across the agent_cli facade files.
library;

import 'dart:async';

import 'package:meta/meta.dart';

import '../model_roles/provider_catalog.dart';

import 'provider_flow.dart';
import 'tui_repl.dart';

import 'agent_cli.dart';

/// Provider-preset helpers for [AgentCli]: the "Add provider" picker and
/// the catalog-specific setup flows it launches.
extension AgentCliProviderPresets on AgentCli {
  /// The preset picker for adding a new provider: catalog presets each
  /// launching their specific setup flow, plus `Custom` as the generic
  /// openai-compatible path.
  /// Internal: shared across the agent_cli facade files.
  @internal
  void openAddProviderPicker() {
    tuiController?.openPicker('addProvider', 'Add provider', [
      ...addProviderItems(),
    ]);
  }

  /// The rows of [openAddProviderPicker]. Every `preset:<name>` key MUST
  /// have a matching entry in [addProviderHandlers] — the picker used to
  /// ship without Copilot even though `/provider copilot` worked, because
  /// this list is hand-maintained (the test asserts the pairing).
  /// Internal: shared across the agent_cli facade files.
  @internal
  List<MenuItem> addProviderItems() => [
    const MenuItem(
      key: 'preset:aiin',
      label: 'AIIN',
      description: 'aiin.by — sign in, API key auto-registered',
    ),
    const MenuItem(
      key: 'preset:openrouter',
      label: 'OpenRouter',
      description: 'OAuth or API key — 300+ models',
    ),
    const MenuItem(
      key: 'preset:chatgpt',
      label: 'ChatGPT (Codex)',
      description: 'account sign-in via OAuth',
    ),
    const MenuItem(
      key: 'preset:copilot',
      label: 'GitHub Copilot',
      description: 'account sign-in via device flow',
    ),
    const MenuItem(
      key: 'preset:codemie',
      label: 'CodeMie',
      description: 'organization SSO sign-in',
    ),
    const MenuItem(
      key: 'preset:dial',
      label: 'DIAL',
      description: 'EPAM DIAL Core — Api key + deployment',
    ),
    const MenuItem(
      key: 'preset:kimi',
      label: 'Kimi',
      description: 'api.kimi.com/coding/v1 — key: KIMI_API_KEY',
    ),
    const MenuItem(
      key: 'preset:zai',
      label: 'Z.AI',
      description: 'GLM models — key: z.ai/manage-apikey/apikey-list',
    ),
    const MenuItem(
      key: 'preset:minimax',
      label: 'MiniMax',
      description: 'api.minimax.io — key: platform.minimax.io/interface-key',
    ),
    const MenuItem(
      key: 'preset:openai',
      label: 'OpenAI',
      description: 'api.openai.com — API key',
    ),
    const MenuItem(
      key: 'preset:anthropic',
      label: 'Anthropic',
      description: 'api.anthropic.com — API key',
    ),
    const MenuItem(
      key: 'preset:google',
      label: 'Google',
      description: 'Gemini models — API key',
    ),
    const MenuItem(
      key: cubePickCustom,
      label: 'Custom',
      description: 'any OpenAI-compatible endpoint',
    ),
  ];

  /// Routes a preset-picker selection to the matching setup flow.
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> tuiPickAddProvider(String key) async {
    if (key == cubePickCustom) return startProviderFlow();
    if (!key.startsWith('preset:')) return;
    await addProviderHandlers[key.substring('preset:'.length)]?.call();
  }

  /// The fresh-install boarding pick (issue #1705): before any other
  /// question, offer the SAME provider list the `/add-provider` picker
  /// shows — presets, `Custom` last — and route the choice like
  /// [tuiPickAddProvider]. Only `Custom` lands in the api-type wizard; a
  /// preset opens its own flow (which prefills or never asks the api
  /// type). Gate convention mirrors [handleOpenRouterAuthMethodChoice]:
  /// hold [providerFlowActive] across the pick, release before handing
  /// off — every sub-flow takes the gate itself.
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> handleFreshInstallProviderChoice() async {
    if (providerFlowActive) return;
    providerFlowActive = true;
    try {
      io.writeln('choose a provider to set up (Ctrl-C to skip)');
      final choice = await pickOption('choose provider', [
        for (final item in addProviderItems())
          (
            item.key.startsWith('preset:')
                ? item.key.substring('preset:'.length)
                : item.key,
            item.label,
            item.description,
          ),
      ]);
      // Release the flow gate so the sub-flow can take its own lock.
      providerFlowActive = false;
      if (choice == null) {
        io.writeln('provider setup cancelled');
      } else if (choice == cubePickCustom) {
        await startProviderFlow();
      } else {
        await addProviderHandlers[choice]?.call();
      }
    } finally {
      providerFlowActive = false;
      promptLineBuffer.clear();
    }
  }

  /// Switches to the catalog Kimi provider (Kimi Code API). The key step
  /// depends on what already resolves for the endpoint:
  ///
  /// - nothing resolves → a masked prompt (empty skips; the switch then
  ///   reports the missing key as before). A freshly typed key becomes a
  ///   saved NAMED registry entry (provider-name step included — the same
  ///   shape the custom wizard produces), so a second Kimi account keeps its
  ///   own name and name-scoped store key instead of overwriting the
  ///   host-scoped slot;
  /// - a key resolves (env / store / a named entry's slot) → a picker: use
  ///   it, or add ANOTHER Kimi with a different key. The second account
  ///   routes into the generic wizard so it lands in its own named entry
  ///   with a name-scoped store key the env var can't shadow on the next
  ///   start.
  ///
  /// The preset picker and the typed `/provider kimi` both land here.
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> handleKimiCommand({String? baseUrl}) async {
    if (providerFlowActive) return;
    providerFlowActive = true;
    // True when the generic wizard took over (it manages the gate itself).
    var handedOff = false;
    try {
      final spec = providerCatalog['kimi']!;
      final url = baseUrl ?? spec.defaultBaseUrl;
      final resolved = providerKeyFor(spec, url);
      final outcome = resolved != null && baseUrl == null
          ? await _kimiResolvedKeyChoice(spec, url)
          : await _kimiFreshKeyPath(spec, url, resolved);
      switch (outcome) {
        case _KimiOutcome.handedOff:
          handedOff = true;
        case _KimiOutcome.switched:
          break;
      }
    } finally {
      if (!handedOff) {
        providerFlowActive = false;
        promptLineBuffer.clear();
      }
    }
  }

  /// The resolved-key branch of [handleKimiCommand]: offer "use it / add a
  /// second account"; the second hands off to the generic wizard.
  Future<_KimiOutcome> _kimiResolvedKeyChoice(
    ProviderSpec spec,
    String url,
  ) async {
    final choice = await pickOption('Kimi API key', [
      (
        'current',
        'Use the resolved key',
        providerKeyLine(spec, url, explicit: false),
      ),
      (
        'another',
        'Use a different API key',
        'adds a separately-named Kimi entry — a second account',
      ),
    ], initialKey: 'current');
    if (choice == null) {
      io.writeln('kimi setup cancelled');
      return _KimiOutcome.switched;
    }
    if (choice == 'another') {
      // Hand off to the wizard: release the gate first, it takes its own.
      providerFlowActive = false;
      startProviderFlow(
        initialType: 'openai',
        initialBaseUrl: url,
        initialModelId: 'k3',
      );
      return _KimiOutcome.handedOff;
    }
    // A catalog switch (resolved key): the previously-active custom entry
    // must stop receiving `/model` memory updates.
    activeCustomName = null;
    final picked = await _kimiPickModel(spec, url, null);
    if (picked == null) {
      io.writeln('kimi setup cancelled');
      return _KimiOutcome.switched;
    }
    await switchProvider(spec, url, picked);
    return _KimiOutcome.switched;
  }

  /// The Kimi model step for the direct-switch branches: providers carry
  /// no default model anymore, so the id comes from the endpoint's live
  /// /models (user picks) or a manual entry — never a hardcoded 'k3'.
  /// Null = cancelled.
  Future<String?> _kimiPickModel(
    ProviderSpec spec,
    String url,
    String? key,
  ) async {
    // The fetch authenticates with the typed key when present, else the
    // saved entry's own key resolution inside the fetch (empty = the
    // endpoint decides; failure falls back to manual entry).
    final ids = await fetchProviderModelIds(spec.name, url, key ?? '');
    if (ids.isNotEmpty) return pickModelFromList(ids, title: 'Kimi model');
    final manual = await askLine('Kimi model id: ');
    final trimmed = manual?.trim() ?? '';
    return trimmed.isEmpty ? null : trimmed;
  }

  /// The no-resolved-key branch of [handleKimiCommand]: ask for a key
  /// (empty = keyless switch); a typed key becomes a NAMED entry.
  Future<_KimiOutcome> _kimiFreshKeyPath(
    ProviderSpec spec,
    String url,
    String? resolved,
  ) async {
    String? typed;
    if (resolved == null) {
      final answer = await askLine(
        'Kimi API key (empty to skip, env ${spec.apiKeyEnvNames.first}): ',
        secret: true,
      );
      if (answer == null) {
        io.writeln('kimi setup cancelled');
        return _KimiOutcome.switched;
      }
      final trimmed = answer.trim();
      typed = trimmed.isEmpty ? null : trimmed;
    }
    final registry = config.customProviders;
    if (typed == null || registry == null) {
      return _kimiImplicitKeyPath(spec, url, typed: typed, resolved: resolved);
    }
    // A freshly typed key is a NEW account: save it as a named entry (the
    // provider-name step every add flow offers), so it lists in /provider
    // and a custom name keeps its key in a name-scoped store slot.
    final name = await askConnectProviderName(
      registry.deriveName(url),
      sameBaseUrl: url,
    );
    if (name == null) {
      io.writeln('kimi setup cancelled');
      return _KimiOutcome.switched;
    }
    final picked = await _kimiPickModel(spec, url, typed);
    if (picked == null) {
      io.writeln('kimi setup cancelled');
      return _KimiOutcome.switched;
    }
    await applyCustomProviderSetup(
      CustomProviderSetup(
        spec: spec,
        baseUrl: url,
        name: name,
        modelId: picked,
        token: typed,
      ),
    );
    return _KimiOutcome.switched;
  }

  /// The keyless/registry-less half of [_kimiFreshKeyPath]: a resolved
  /// env/store key stays an implicit resolution inside `switchProvider`
  /// (the "key: KIMI_API_KEY" line, no re-store); a keyless switch
  /// reports the missing key as before. Without a registry there is
  /// nothing to save an entry into — the plain catalog switch still
  /// stores the typed key under the host slot.
  Future<_KimiOutcome> _kimiImplicitKeyPath(
    ProviderSpec spec,
    String url, {
    required String? typed,
    required String? resolved,
  }) async {
    activeCustomName = null;
    final picked = await _kimiPickModel(spec, url, typed ?? resolved);
    if (picked == null) {
      io.writeln('kimi setup cancelled');
      return _KimiOutcome.switched;
    }
    await switchProvider(spec, url, picked, token: typed);
    return _KimiOutcome.switched;
  }

  /// Preset name → the setup flow it launches.
  /// Internal: shared across the agent_cli facade files.
  @internal
  Map<String, Future<void> Function()> get addProviderHandlers => {
    'aiin': () => handleAiinConnectCommand(),
    'openrouter': () => handleOpenRouterAuthMethodChoice(),
    'chatgpt': () => handleChatGptOAuthCommand(headless: false),
    'copilot': () => handleCopilotConnectCommand(),
    'codemie': () => handleCodeMieAuthMethodChoice(),
    'dial': () => startDialProviderSetup(),
    'openai': () async => startProviderFlow(initialType: 'openai'),
    'anthropic': () async => startProviderFlow(initialType: 'anthropic'),
    'google': () async => startProviderFlow(initialType: 'google'),
    'kimi': handleKimiCommand,
    'zai': () async => startProviderFlow(
      initialType: 'openai',
      initialBaseUrl: 'https://api.z.ai/api/coding/paas/v4',
      initialName: 'z.ai',
      initialModelId: 'glm-4.5',
    ),
    'minimax': () async => startProviderFlow(
      initialType: 'minimax',
      initialBaseUrl: 'https://api.minimax.io/v1',
      initialName: 'minimax',
      initialModelId: 'MiniMax-M3',
    ),
  };

  /// Catalog providers deliberately NOT offered as "Add provider" presets,
  /// each with the reason. The picker test asserts the catalog is exactly
  /// `presets ∪ exclusions` — adding a provider to the catalog without
  /// touching this file fails the test, so the Copilot-style "works as a
  /// typed command, missing from the menu" gap cannot come back silently.
  /// Today every catalog provider has a preset: the map is empty ON
  /// PURPOSE; an entry looks like `'name': 'why there is no preset'`.
  /// Internal: shared across the agent_cli facade files.
  @internal
  Map<String, String> get addProviderExclusions => const {};
}

/// Terminal outcomes of the kimi flow branches (gate handling differs).
enum _KimiOutcome { handedOff, switched }
