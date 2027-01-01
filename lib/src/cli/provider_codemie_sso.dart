/// The CodeMie SSO/session block of the provider commands (issue #1809
/// + #1921): the SSO connect/apply flow, the guided project/model
/// setup, the cookie switch, the model picker, and the host-name
/// derivation. Split out of `provider_commands.dart` for the repo's
/// 2800-line size gate — a facade library importing `agent_cli.dart`,
/// so the extension reaches the class's public/@internal surface with
/// no other change.
library;

import 'dart:async';

import 'package:meta/meta.dart';

import '../model.dart';
import '../model_roles/provider_catalog.dart';
import '../model_roles/vision_models.dart';
import '../providers/codemie_sso.dart';

import 'codemie_sso_server.dart';
import 'custom_providers.dart';
import 'openrouter_oauth_server.dart';

import 'agent_cli.dart';

typedef StringStringPair = (String?, String?);

/// Where a cookie SSO login lands (gh-2795): the pre-existing entry on
/// the endpoint (null on a first add / registry-less host), the resolved
/// provider name, its secure-store key slot, and the same-account flag
/// that drives the guided picker's keep-current rows.
final class CodeMieSsoLanding {
  const CodeMieSsoLanding({
    required this.existing,
    required this.name,
    required this.keyName,
    required this.sameAccount,
  });

  final CustomProviderEntry? existing;
  final String name;
  final String keyName;
  final bool sameAccount;
}

extension ProviderCodeMieSso on AgentCli {
  /// Runs the CodeMie SSO flow and applies the resulting credentials.
  /// [offerName] is true only for the explicit add flows (typed command,
  /// auth-method picker): the automatic re-authorizations (startup, saved
  /// entry switch, mid-stream expiry) keep the existing entry's name — or
  /// the derived default — without interrupting the recovery with a prompt.
  /// [noBrowser] (the `--no-browser` flag) skips the automatic browser
  /// launch — the URL prints prominently instead (gh-1450).
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> handleCodeMieSsoCommand(
    String codeMieUrl, {
    bool offerName = false,
    bool noBrowser = false,
  }) async {
    if (providerFlowActive) return;
    providerFlowActive = true;
    try {
      final authenticate =
          config.codeMieSsoAuthenticateFn ??
          (url, onStatus) => runCodeMieSsoCliFlow(
            codeMieUrl: url,
            onStatus: onStatus,
            shouldOpenBrowserFn: () =>
                shouldLaunchBrowser(noBrowserFlag: noBrowser),
          );
      final credentials = await authenticate(codeMieUrl, io.writeln);
      if (credentials != null) {
        await applyCodeMieSsoCredentials(credentials, offerName: offerName);
      }
    } catch (e) {
      io.writeln('CodeMie SSO failed: $e');
    } finally {
      providerFlowActive = false;
      promptLineBuffer.clear();
    }
  }

  /// Saves the SSO session: the full cookie string becomes the stored "key"
  /// of a saved custom provider pointing at `<apiUrl>/v1` (re-login replaces
  /// the key). The model's headers carry a `cookie:` entry so the
  /// openai-completions adapter sends Cookie-header auth instead of the
  /// default `authorization: Bearer`. After saving, runs the guided
  /// project → model selection (matching the CodeMie CLI's setup flow) so
  /// the user lands on a working connection — on EVERY connect now
  /// (issue #1809 AC2): a re-login to the same entry leads the project
  /// picker with a keep-current row. [offerName] gates the provider-name
  /// step (explicit add flows only — see the caller).
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> applyCodeMieSsoCredentials(
    CodeMieBrowserCredentials credentials, {
    bool offerName = false,
  }) async {
    // A JWT-only callback (or a both-forms callback whose cookies lost the
    // /v1/user acceptance check — gh-2795 AC1/AC3) follows the existing JWT
    // apply path: guided project/model setup, saved entry, Bearer auth.
    if (credentials is CodeMieJwtCredentials) {
      await applyCodeMieJwtBrowserCredentials(
        codeMieOrgUrl(credentials.apiUrl),
        credentials.jwtToken,
        offerName: offerName,
      );
      return;
    }
    if (credentials is! CodeMieCookieCredentials) {
      io.writeln('CodeMie SSO carried no usable credential form — aborted');
      return;
    }
    final cookie = credentials.authToken;
    if (cookie.isEmpty) {
      io.writeln('CodeMie SSO carried no cookies — aborted');
      return;
    }
    final baseUrl = '${credentials.apiUrl}/v1';
    final spec = providerCatalog['openai']!;
    final landing = await _resolveCodeMieSsoLanding(
      baseUrl,
      offerName: offerName,
    );
    await storeProviderToken(spec, baseUrl, cookie, keyName: landing.keyName);

    // Guided project → model selection. It runs for a NEW account AND on a
    // re-login to the SAME entry (issue #1809 AC2 — the old sameAccount
    // skip hid the picker from every re-auth path): the re-login leads the
    // picker with a keep-current row, so Enter keeps the existing
    // project/model while a pick switches.
    final guided = await _codemieGuidedSetup(
      credentials.apiUrl,
      cookie,
      currentProject: landing.sameAccount ? landing.existing?.project : null,
      currentModelId: landing.sameAccount ? landing.existing?.modelId : null,
      // The name step already ran above — the fetch rides the final
      // (possibly user-chosen) identity's binding.
      providerName: landing.name,
    );
    final (guidedProject, guidedModelId) = guided;
    final project =
        guidedProject ??
        (landing.sameAccount ? landing.existing?.project : null);
    final modelId =
        guidedModelId ?? landing.existing?.modelId ?? agent.state.model.id;

    if (config.customProviders != null) {
      config.customProviders!.add(
        CustomProviderEntry(
          name: landing.name,
          apiType: 'openai',
          baseUrl: baseUrl,
          modelId: modelId,
          keyName: landing.keyName,
          authMethod: CustomProviderAuthMethod.sso,
          project: project,
        ),
      );
      activeCustomName = landing.name;
      io.writeln('saved provider ${landing.name} (listed first in /provider)');
    }
    await switchCodeMieProvider(
      spec,
      baseUrl,
      modelId,
      cookie,
      landing.keyName,
      project: project,
      providerName: landing.name,
    );
    final expiresAt = credentials.expiresAt;
    io.writeln(
      expiresAt == null
          ? 'CodeMie session expiry unknown — used until the server '
                'rejects it — re-run /provider codemie sso to renew'
          : 'CodeMie session expires in '
                '~${(expiresAt - DateTime.now().millisecondsSinceEpoch) ~/ 3600000}h '
                '— re-run /provider codemie sso to renew',
    );
  }

  /// Resolves WHERE a cookie SSO login lands: the existing entry on the
  /// endpoint (re-login), the resolved provider name (explicit connects
  /// ask; auto re-authorizations keep the entry's name silently —
  /// issue #1809), its secure-store key slot, and whether the login is
  /// the SAME account (guides the project/model picker's keep-current
  /// row). Split out of [applyCodeMieSsoCredentials] to keep both under
  /// the CRAP ratchet (gh-1234 gate, threshold 12.0).
  Future<CodeMieSsoLanding> _resolveCodeMieSsoLanding(
    String baseUrl, {
    required bool offerName,
  }) async {
    final registry = config.customProviders;
    final existing = registry != null
        ? entryForBaseUrl(registry, baseUrl)
        : null;
    final defaultName =
        existing?.name ?? registry?.deriveName(baseUrl) ?? 'codemie';
    final name = offerName && registry != null
        ? (await askConnectProviderName(defaultName, sameBaseUrl: baseUrl)) ??
              defaultName
        : defaultName;
    return CodeMieSsoLanding(
      existing: existing,
      name: name,
      keyName: CustomProviderRegistry.keyNameFor(baseUrl, providerName: name),
      sameAccount: existing != null && name == existing.name,
    );
  }

  /// Post-SSO guided setup: fetch projects, let the user pick one, then
  /// fetch and pick a model. Returns the (project, modelId) pair — a null
  /// modelId is a cancel. Dispatches to the config-injected guided setup
  /// (a test seam returning a model id only — the project stays null), or
  /// the real flow, which leads a re-login with a keep-current row
  /// ([currentModelId] set, issue #1809 AC2).
  Future<StringStringPair> _codemieGuidedSetup(
    String apiBase,
    String cookie, {
    String? currentProject,
    String? currentModelId,
    required String providerName,
  }) async {
    final override = config.codeMieGuidedSetupFn;
    if (override != null) {
      final modelId = await override(apiBase, cookie, pickOption, askLine);
      return (null, modelId);
    }
    return codemiePickProjectAndModel(
      apiBase,
      cookie,
      currentProject: currentProject,
      currentModelId: currentModelId,
      providerName: providerName,
    );
  }

  /// Switches to a CodeMie provider using Cookie-header auth instead of the
  /// default Bearer token. The cookie string is stored as the session key
  /// (for `/models` fetches and key status display), but the openai-completions
  /// adapter receives an empty apiKey (so it skips `authorization: Bearer`)
  /// while the model's `headers` carry `cookie: <full cookie string>`.
  /// [project] rides as the `x-codemie-project` header (issue #1809).
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> switchCodeMieProvider(
    ProviderSpec spec,
    String baseUrl,
    String modelId,
    String cookie,
    String keyName, {
    String? project,
    required String providerName,
  }) async {
    final modelLine = modelId == agent.state.model.id
        ? '  model unchanged: $modelId — use /model to change'
        : '  model: $modelId';
    providerKind = spec.kind;
    // The cookie is the "key" for session/display purposes, but the stream
    // function gets an empty string so the adapter generates NO authorization
    // header; the cookie rides in via model.headers instead.
    apiKey = cookie;
    explicitToken = true;
    // The SAVED ENTRY's name keys the `providers:` gate — `spec` here is
    // the catalog openai spec, never the binding identity (issue #1921
    // round-4: keying 'openai' sent bound entries' cookie-bearing chat
    // traffic direct).
    streamFunction = catalogStreamFunction(
      spec.kind,
      '',
      providerName: providerName,
    );
    agent.streamFunction = streamFunction;
    // The cached model list belongs to the previous provider/endpoint —
    // clear BEFORE the build so the rebuilt model's input modalities are
    // derived from THIS endpoint, never the previous provider's verdict
    // (gh-2466 review: the modalities cache is cleared alongside its
    // siblings).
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
      input: switchInputModalities(modelId),
      cost: builtModel.cost,
      contextWindow: builtModel.contextWindow,
      maxTokens: builtModel.maxTokens,
      // Cookie-header auth: the adapter sees an empty apiKey (no Bearer) and
      // merges model.headers, adding `cookie: <full cookie jar>` — plus the
      // picked project (issue #1809 AC4) and the always-on client header
      // (issue #2426 budget attribution).
      headers: {
        ...codeMieRequestHeaders,
        'cookie': cookie,
        codeMieProjectHeader: ?project,
      },
      compat: builtModel.compat,
      maxImages: builtModel.maxImages,
    );
    unawaited(refreshModelCache());
    await session?.appendModelChange(
      provider: spec.name,
      modelId: modelId,
      // A LIVE switch records the pin too (gh-1000 AC1, round-3 review).
      baseUrl: baseUrl,
      customProvider: activeCustomName,
    );
    io.writeln('switched provider to ${spec.name} (${spec.api})');
    io.writeln('  endpoint: $baseUrl');
    io.writeln('  key: SSO cookie (saved as $keyName)');
    io.writeln(modelLine);
    printRoleModelsNote();
    await config.onProviderChanged?.call(providerKind, apiKey);
    unawaited(AgentCliTools(this).rebuildToolAvailability());
  }

  /// Step 2: fetch and pick a CodeMie model (or manual entry).
  /// [providerName] keys the `providers:` `network:` proxy gate (issue
  /// #1921) — the fetch rides the same bound client as the chat stream.
  /// [project] rides the `x-codemie-project` header (issue #1941).
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<String?> codemiePickModel(
    String apiBase,
    String cookie, {
    required String providerName,
    String? project,
  }) async {
    io.writeln('fetching CodeMie models...');
    final models =
        await fetchCodeMieModels(
          '$apiBase/v1',
          cookie,
          project: project,
          client: modelFetchClient(providerName),
        ).catchError((e) {
          return const <String>[];
        });
    if (models.isEmpty) {
      io.writeln('no models available — set one with /model <id>');
      return null;
    }
    return pickModelFromList(models);
  }

  /// Picks a model from the fetched list, falling back to manual entry.
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<String?> pickModelFromList(
    List<String> models, {
    String title = 'CodeMie model',
  }) async {
    final modelPick = await pickOption(title, [
      for (final id in models) (id, id, visionMarker(id)),
      ('', '+ enter manually', ''),
    ]);
    if (modelPick == null) return null;
    if (modelPick.isNotEmpty) return modelPick;
    return manualModelId();
  }

  /// Reads a manually entered model id from the user.
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<String?> manualModelId() async {
    final manual = await askLine("model id: ");
    return manual?.trim().isEmpty == false ? manual!.trim() : null;
  }

  /// The host-derived provider name for a CodeMie API base URL (the same
  /// candidate `CustomProviderRegistry.deriveName` builds, WITHOUT the
  /// dedupe suffix — re-login lookups need the plain name).
  /// Internal: shared across the agent_cli facade files.
  @internal
  String codeMieHostName(String baseUrl) {
    final uri = Uri.tryParse(baseUrl);
    var host = uri?.host ?? baseUrl;
    if (host.isEmpty) return 'codemie';
    final port = uri?.port;
    final defaultPort = uri?.scheme == 'https' ? 443 : 80;
    if (port != null && port != defaultPort) host = '$host:$port';
    return host;
  }
}
