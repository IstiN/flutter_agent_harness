/// CodeMie-specific provider command handling: the `/provider codemie ...`
/// subcommands (SSO and JWT Bearer) and switching to saved CodeMie entries.
///
/// Split out of `provider_commands.dart` to keep that file under the repo's
/// 2800-line size gate. A facade library importing `agent_cli.dart`, so the
/// extension reaches the class's public/@internal surface with no other
/// change.
library;

import 'dart:async';

import 'package:meta/meta.dart';

import '../model.dart';
import '../model_roles/provider_catalog.dart';
import '../model_roles/vision_models.dart';
import '../providers/codemie_sso.dart';

import 'custom_providers.dart';
import 'tui_theme.dart';

import 'agent_cli.dart';

typedef StringStringPair = (String?, String?);

/// The picker key of the "keep current project/model" row (issue #1809
/// AC2): a re-login to an existing entry keeps the working pair unless
/// the user picks a project anew. The leading space makes a collision
/// with a real project impossible — both projects fetches trim names
/// (`_filterAppNames`), so no fetched project can ever equal this key.
const _codeMieKeepCurrent = ' keep current';

/// CodeMie provider command handlers. Imports [AgentCli], so the
/// extension body reaches the class's public/@internal surface and the
/// helpers in the sibling facade libraries.
/// Internal: shared across the agent_cli facade files. (Naming only: an
/// unnamed extension is library-private and cannot cross the partless
/// boundary.)
extension AgentCliCodeMieCommands on AgentCli {
  /// The `/provider codemie ...` dispatcher. Supports:
  ///
  /// - `/provider codemie` (no args) — asks whether to use SSO or JWT Bearer.
  /// - `/provider codemie sso [orgUrl] [--no-browser]` — browser SSO flow.
  /// - `/provider codemie jwt [orgUrl] [token]` — JWT Bearer token flow.
  ///
  /// Returns true when the command targeted CodeMie.
  /// Internal: shared across the agent_cli facade files.
  @internal
  bool startCodeMieArg(List<String> args) {
    if (args.first != 'codemie') return false;
    if (args.length == 1) {
      unawaited(handleCodeMieAuthMethodChoice());
      return true;
    }
    final sub = args[1];
    if (sub == 'sso') return _startCodeMieSsoArg(args);
    if (sub == 'jwt') return _startCodeMieJwtArg(args);
    _printCodeMieUsage();
    return true;
  }

  /// Dispatches `/provider codemie sso [orgUrl] [--no-browser]`. The
  /// `--no-browser` flag skips the automatic browser launch — the URL
  /// prints prominently instead (gh-1450).
  bool _startCodeMieSsoArg(List<String> args) {
    final rest = args.skip(2).toList();
    final noBrowser = rest.contains('--no-browser');
    final urlArgs = rest.where((a) => a != '--no-browser').toList();
    final url = urlArgs.isNotEmpty ? urlArgs.first : defaultCodeMieBaseUrl;
    if (urlArgs.length > 1 || !_isHttpUrl(url)) {
      io.writeln('usage: /provider codemie sso [orgUrl] [--no-browser]');
      return true;
    }
    unawaited(
      handleCodeMieSsoCommand(url, offerName: true, noBrowser: noBrowser),
    );
    return true;
  }

  /// Dispatches `/provider codemie jwt [orgUrl] [token]`.
  bool _startCodeMieJwtArg(List<String> args) {
    final url = args.length > 2 ? args[2] : defaultCodeMieBaseUrl;
    final token = args.length > 3 ? args[3] : null;
    if (args.length > 4 || !_isHttpUrl(url)) {
      io.writeln('usage: /provider codemie jwt [orgUrl] [token]');
      return true;
    }
    unawaited(_handleCodeMieJwtCommand(url, token));
    return true;
  }

  /// True when [value] starts with `http://` or `https://`.
  bool _isHttpUrl(String value) =>
      value.startsWith('http://') || value.startsWith('https://');

  /// Prints the CodeMie subcommand usage line.
  void _printCodeMieUsage() {
    io.writeln(
      'usage: /provider codemie [sso [orgUrl] [--no-browser] | '
      'jwt [orgUrl] [token]]',
    );
  }

  /// Prompts for the CodeMie organization URL (Enter applies the hosted
  /// default — issue #1809 AC1: bare `/provider codemie` no longer lands
  /// silently on the default deployment), asks whether to use SSO or JWT
  /// Bearer auth, then runs the chosen flow with the typed URL. The
  /// sub-flows manage [providerFlowActive] themselves, so this picker
  /// releases the gate before handing off.
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> handleCodeMieAuthMethodChoice() async {
    if (providerFlowActive) return;
    providerFlowActive = true;
    try {
      final typed = await askLine('CodeMie URL [$defaultCodeMieBaseUrl]: ');
      if (typed == null) {
        io.writeln('CodeMie setup cancelled');
        return;
      }
      final trimmed = typed.trim();
      var orgUrl = trimmed.isEmpty ? defaultCodeMieBaseUrl : trimmed;
      // A bare host is the most natural thing to type at a URL prompt —
      // default the scheme the way codeMieApiBase normalizes the path
      // side. Explicit non-http schemes still reject below.
      if (!orgUrl.contains('://')) orgUrl = 'https://$orgUrl';
      if (!_isHttpUrl(orgUrl)) {
        io.writeln(
          'invalid CodeMie URL: $trimmed (expected http:// or https://)',
        );
        return;
      }
      final choice = await pickOption('CodeMie sign-in method', [
        (
          'sso',
          'Browser SSO',
          'enterprise sign-in via the organization portal',
        ),
        ('jwt', 'JWT Bearer token', 'headless/CI token (paste your JWT)'),
      ]);
      if (choice == null) {
        io.writeln('CodeMie setup cancelled');
        return;
      }
      // Release the flow gate so the sub-flow can take its own lock.
      providerFlowActive = false;
      if (choice == 'sso') {
        await handleCodeMieSsoCommand(orgUrl, offerName: true);
      } else {
        await _handleCodeMieJwtCommand(orgUrl, null);
      }
    } finally {
      providerFlowActive = false;
      promptLineBuffer.clear();
    }
  }

  /// Runs the CodeMie JWT Bearer flow: asks for the organization URL and a JWT
  /// token, validates it, fetches models, saves the provider, and switches.
  /// An explicit [token] skips the prompt (scriptable form).
  Future<void> _handleCodeMieJwtCommand(
    String codeMieUrl,
    String? token,
  ) async {
    if (providerFlowActive) return;
    providerFlowActive = true;
    try {
      final orgUrl = codeMieUrl;

      final jwtToken = token ?? await askLine('JWT token: ', secret: true);
      if (jwtToken == null || jwtToken.trim().isEmpty) {
        io.writeln('CodeMie JWT setup cancelled');
        return;
      }
      final trimmedToken = jwtToken.trim();

      if (!isCodeMieJwtToken(trimmedToken)) {
        io.writeln(
          'Invalid JWT token format (expected header.payload.signature)',
        );
        return;
      }
      if (codeMieJwtExpired(trimmedToken)) {
        final expiresAt = codeMieJwtExpiresAtMs(trimmedToken);
        final when = expiresAt != null
            ? DateTime.fromMillisecondsSinceEpoch(expiresAt).toIso8601String()
            : 'already';
        io.writeln('JWT token expired on $when');
        return;
      }

      // The guided flow speaks the SSO convention: apiBase WITHOUT the
      // /v1 segment (the project fetch appends /v1/user itself); baseUrl
      // (the registry URL) keeps it.
      final apiBase = codeMieApiBase(orgUrl);
      final baseUrl = '$apiBase/v1';
      // The guided flow's keep-current row needs the entry that already
      // serves this endpoint (issue #1809 AC2/AC5).
      final registry = config.customProviders;
      final existing = registry != null
          ? entryForBaseUrl(registry, baseUrl)
          : null;
      final (project, modelId) = await _codemieJwtGuidedSetup(
        apiBase,
        trimmedToken,
        currentProject: existing?.project,
        currentModelId: existing?.modelId,
      );
      if (modelId == null || modelId.isEmpty) {
        io.writeln('CodeMie JWT setup cancelled');
        return;
      }

      await _applyCodeMieJwtCredentials(
        orgUrl,
        baseUrl,
        trimmedToken,
        modelId,
        project: project,
        offerName: true,
      );
    } catch (e) {
      io.writeln('CodeMie JWT setup failed: $e');
    } finally {
      providerFlowActive = false;
      promptLineBuffer.clear();
    }
  }

  /// Guided setup for JWT Bearer auth: fetch and pick a project (issue
  /// #1809 AC5 — the same step the SSO flow runs, Bearer-authenticated),
  /// then fetch and pick a model. Returns the (project, modelId) pair;
  /// a null modelId is a cancel. A re-login to an existing entry leads
  /// the project picker with a keep-current row.
  Future<StringStringPair> _codemieJwtGuidedSetup(
    String apiBase,
    String jwtToken, {
    String? currentProject,
    String? currentModelId,
  }) async {
    final project = await _codemiePickProject(
      apiBase,
      jwtToken: jwtToken,
      currentProject: currentProject,
      currentModelId: currentModelId,
      providerName: _codeMieGateIdentity(apiBase),
    );
    if (project == _codeMieKeepCurrent) {
      return (currentProject, currentModelId);
    }
    io.writeln('fetching CodeMie models...');
    final models =
        await fetchCodeMieModelsWithJwt(
          '$apiBase/v1',
          jwtToken,
          // The just-picked project scopes the list (issue #1941).
          project: project,
          // The best-known identity at fetch time: the existing entry's
          // name (re-login/refresh), else the CodeMie default. First-add
          // cannot know the user-chosen name yet (the name step runs
          // after this fetch) — documented one-shot exception in
          // docs/proxy.md.
          client: modelFetchClient(_codeMieGateIdentity(apiBase)),
        ).catchError((_) {
          return const <String>[];
        });
    return (project, await _codemiePickModelFromList(models));
  }

  /// Picks a model from the fetched list, falling back to manual entry.
  Future<String?> _codemiePickModelFromList(List<String> models) async {
    final modelPick = await pickOption('CodeMie model', [
      for (final id in models) (id, id, visionMarker(id)),
      ('', '+ enter manually', ''),
    ]);
    if (modelPick == null) return null;
    if (modelPick.isNotEmpty) return modelPick;
    final manual = await askLine('model id: ');
    return manual?.trim().isNotEmpty == true ? manual!.trim() : null;
  }

  /// The best-known `providers:` `network:` binding identity for a
  /// CodeMie fetch against [baseUrl] (issue #1921): the existing entry's
  /// user-chosen name when one is already saved (re-login / credential
  /// refresh — its binding, if any, applies), else the CodeMie default.
  /// A FIRST-add flow asks for the name only after the guided fetch, so
  /// the fetch cannot know the final name yet — the documented one-shot
  /// first-add exception in docs/proxy.md.
  String _codeMieGateIdentity(String baseUrl) {
    final registry = config.customProviders;
    final existing = registry != null
        ? entryForBaseUrl(registry, baseUrl)
        : null;
    return existing?.name ?? 'codemie';
  }

  /// The shared JWT-apply entry for a BROWSER-obtained JWT credential
  /// (gh-2795): a JWT-only SSO callback — or a both-forms callback whose
  /// cookies lost the `/v1/user` acceptance check — lands here after the
  /// flow already holds the validated token. Runs the guided project →
  /// model setup (Bearer-authenticated) and saves/switches the provider,
  /// replacing the saved entry for the same origin (a stale cookie cannot
  /// shadow a fresh JWT and vice versa — AC5). [offerName] gates the
  /// provider-name step (explicit add flows only).
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> applyCodeMieJwtBrowserCredentials(
    String orgUrl,
    String jwtToken, {
    bool offerName = false,
  }) async {
    final apiBase = codeMieApiBase(orgUrl);
    final baseUrl = '$apiBase/v1';
    final registry = config.customProviders;
    final existing = registry != null
        ? entryForBaseUrl(registry, baseUrl)
        : null;
    final (project, modelId) = await _codemieJwtGuidedSetup(
      apiBase,
      jwtToken,
      currentProject: existing?.project,
      currentModelId: existing?.modelId,
    );
    if (modelId == null || modelId.isEmpty) {
      io.writeln('CodeMie JWT setup cancelled');
      return;
    }
    await _applyCodeMieJwtCredentials(
      orgUrl,
      baseUrl,
      jwtToken,
      modelId,
      project: project,
      offerName: offerName,
    );
  }

  /// Saves a CodeMie JWT Bearer provider entry and switches to it. A first
  /// connect offers the provider-name step every add flow has (a cancel
  /// keeps the derived default — the token is already validated); a
  /// re-connect keeps the existing entry's name. [project] is the guided
  /// setup's pick, sent as the `x-codemie-project` header (issue #1809).
  /// [offerName] (gh-2795) gates the name step: false keeps the existing /
  /// derived name silently (the browser-credential apply path).
  Future<void> _applyCodeMieJwtCredentials(
    String orgUrl,
    String baseUrl,
    String jwtToken,
    String modelId, {
    String? project,
    bool offerName = true,
  }) async {
    final registry = config.customProviders;
    final existing = registry != null
        ? entryForBaseUrl(registry, baseUrl)
        : null;
    final defaultName =
        existing?.name ?? registry?.deriveName(baseUrl) ?? 'codemie';
    // Explicit JWT connect always asks for a name — Enter keeps the
    // existing entry (same-account token refresh), a new name creates a
    // separate entry for a second account. The browser-credential apply
    // path (offerName: false) keeps the derived name silently (gh-2795).
    final name = registry == null || !offerName
        ? defaultName
        : (await askConnectProviderName(defaultName, sameBaseUrl: baseUrl)) ??
              defaultName;
    final keyName = CustomProviderRegistry.keyNameFor(
      baseUrl,
      providerName: name,
    );
    final spec = providerCatalog['openai']!;
    await storeProviderToken(spec, baseUrl, jwtToken, keyName: keyName);

    if (registry != null) {
      registry.add(
        CustomProviderEntry(
          name: name,
          apiType: 'openai',
          baseUrl: baseUrl,
          modelId: modelId,
          keyName: keyName,
          authMethod: CustomProviderAuthMethod.jwt,
          project: project,
        ),
      );
      activeCustomName = name;
      io.writeln('saved provider $name (listed first in /provider)');
    }
    await switchCodeMieJwtProvider(
      spec,
      baseUrl,
      modelId,
      jwtToken,
      keyName,
      project: project,
      providerName: name,
    );
    final expiresAt = codeMieJwtExpiresAtMs(jwtToken);
    if (expiresAt != null) {
      final hours =
          (expiresAt - DateTime.now().millisecondsSinceEpoch) ~/ 3600000;
      io.writeln('CodeMie JWT token expires in ~${hours}h');
    }
  }

  /// Switches to a CodeMie provider using JWT Bearer auth. The token is stored
  /// as the session key and passed to the openai-completions adapter as the
  /// regular Bearer apiKey (no cookie header needed). [project] rides as the
  /// `x-codemie-project` header on the model (issue #1809).
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> switchCodeMieJwtProvider(
    ProviderSpec spec,
    String baseUrl,
    String modelId,
    String jwtToken,
    String keyName, {
    String? project,
    required String providerName,
  }) async {
    final modelLine = modelId == agent.state.model.id
        ? '  model unchanged: $modelId — use /model to change'
        : '  model: $modelId';
    providerKind = spec.kind;
    apiKey = jwtToken;
    explicitToken = true;
    streamFunction = catalogStreamFunction(
      spec.kind,
      jwtToken,
      // The SAVED ENTRY's name keys the `providers:` gate — `spec` is the
      // catalog openai spec, never the binding identity (issue #1921
      // round-4).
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
      headers: {...?builtModel.headers, codeMieProjectHeader: ?project},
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
    io.writeln('  key: JWT Bearer token (saved as $keyName)');
    io.writeln(modelLine);
    await config.onProviderChanged?.call(providerKind, apiKey);
    unawaited(AgentCliTools(this).rebuildToolAvailability());
  }

  /// Switches to a saved CodeMie provider, dispatching on its auth method:
  /// SSO cookie auth or JWT Bearer auth.
  Future<void> switchToSavedCodeMieProvider(CustomProviderEntry entry) async {
    final keyName = entry.keyName;
    final token = keyName != null ? config.secureKeys?.read(keyName) : null;
    activeCustomName = entry.name;

    if (entry.authMethod == CustomProviderAuthMethod.jwt ||
        (token != null && isCodeMieJwtToken(token))) {
      await _switchSavedCodeMieJwt(entry, token, keyName);
      return;
    }
    // SSO cookie auth (default for legacy CodeMie entries — RULE-M: the
    // `/code-assistant-api/` marker routed here, not `authMethod`). A raw
    // non-cookie token on a non-explicit-so entry is not valid cookie
    // auth: restart the login instead of sending it mis-shaped (gh-2424
    // E4). An explicit `sso` entry keeps the stored value verbatim.
    final legacyRawToken =
        entry.authMethod != CustomProviderAuthMethod.sso &&
        token != null &&
        !_looksLikeCookieHeader(token);
    if (token == null ||
        token.isEmpty ||
        legacyRawToken ||
        codeMieCookieExpired(token)) {
      final orgUrl = codeMieOrgUrl(entry.baseUrl);
      io.writeln(
        'CodeMie session expired or missing — restarting SSO for $orgUrl...',
      );
      await handleCodeMieSsoCommand(orgUrl);
      return;
    }
    await switchCodeMieProvider(
      entry.spec,
      entry.baseUrl,
      entry.modelId,
      token,
      keyName ?? '',
      project: entry.project,
      providerName: entry.name,
    );
  }

  /// The JWT leg of [switchToSavedCodeMieProvider]: validates the saved
  /// token (present, unexpired) then applies it.
  Future<void> _switchSavedCodeMieJwt(
    CustomProviderEntry entry,
    String? token,
    String? keyName,
  ) async {
    if (token == null || token.isEmpty) {
      io.writeln('CodeMie JWT token missing — re-run /provider codemie jwt');
      return;
    }
    if (codeMieJwtExpired(token)) {
      io.writeln('CodeMie JWT token expired — re-run /provider codemie jwt');
      return;
    }
    await switchCodeMieJwtProvider(
      entry.spec,
      entry.baseUrl,
      entry.modelId,
      token,
      keyName ?? '',
      project: entry.project,
      providerName: entry.name,
    );
  }

  /// Restores CodeMie SSO cookie auth on startup when the saved
  /// provider/model/baseUrl triple points at a CodeMie custom provider.
  /// Without this, the stored cookie is sent as `Authorization: Bearer`,
  /// which CodeMie rejects with a 302 redirect to the SSO portal.
  ///
  /// If the cookie is expired, SSO is restarted immediately instead of
  /// waiting for the first request to fail with a 302.
  /// Internal: shared across the agent_cli facade files.
  @internal
  void restoreCodeMieCookieAuthIfNeeded() {
    final registry = config.customProviders;
    if (registry == null) return;
    final model = agent.state.model;
    final entry = findCodeMieSsoEntry(registry, model.baseUrl);
    if (entry == null) return;
    final cookie = resolveCodeMieCookie(entry.keyName);
    if (cookie == null || cookie.isEmpty) return;

    // A legacy entry's raw non-cookie token is NOT valid cookie auth —
    // re-run the SSO login instead of sending it mis-shaped (gh-2424 E4).
    final legacyRawToken =
        entry.authMethod != CustomProviderAuthMethod.sso &&
        !_looksLikeCookieHeader(cookie);
    if (legacyRawToken || codeMieCookieExpired(cookie)) {
      final orgUrl = codeMieOrgUrl(entry.baseUrl);
      io.writeln(
        tuiWarning(
          'CodeMie session expired — opening browser to re-authorize $orgUrl...',
        ),
      );
      unawaited(handleCodeMieSsoCommand(orgUrl));
      return;
    }

    _applyCodeMieCookieAuth(entry, cookie);
  }

  /// The saved entry serving [baseUrl] with SSO cookie auth — the boot
  /// restore's classification function.
  ///
  /// RULE-M (gh-2424): CodeMie-ness is the `/code-assistant-api(/|$)` URL
  /// marker (`isCodeMieBaseUrl`), NOT `authMethod` alone — entries saved
  /// before the field existed parse as the `apiKey` default yet are SSO
  /// entries, and the `/v1`-less spelling `codeMieApiBase` normalizes to
  /// must match too. The `-proxy` marker-shaped twin stays out.
  ///
  /// RULE-P: an explicit `authMethod` always wins — `jwt` never matches
  /// (its Bearer token must not be hijacked into a Cookie header). A
  /// JWT-shaped resolved credential is the shape tie-breaker for the
  /// ambiguous legacy case: a stored JWT rides the Bearer path even with
  /// no recorded `authMethod`.
  /// Internal: shared across the agent_cli facade files.
  @internal
  CustomProviderEntry? findCodeMieSsoEntry(
    CustomProviderRegistry registry,
    String baseUrl,
  ) {
    bool isSsoEntry(CustomProviderEntry e) {
      if (!isCodeMieBaseUrl(e.baseUrl)) return false;
      if (e.authMethod == CustomProviderAuthMethod.jwt) return false;
      final token = resolveCodeMieCookie(e.keyName);
      if (token != null && isCodeMieJwtToken(token)) return false;
      return true;
    }

    return registry.entries
        .where((e) => e.baseUrl == baseUrl && isSsoEntry(e))
        .firstOrNull;
  }

  /// True when [value] carries cookie-header shape (`k=v[;...]`) — the
  /// one heuristic `resolveCodeMieCookie`'s legacy apiKey fallback and
  /// the gh-2424 raw-token guards share. A value without `=`/`;` is a raw
  /// API key, never a cookie jar.
  bool _looksLikeCookieHeader(String value) =>
      value.contains('=') || value.contains(';');

  @internal
  String? resolveCodeMieCookie(String? keyName) {
    // The cookie lives in the secure store under the saved entry's keyName.
    // Do NOT trust config.apiKey here: if the user has OPENAI_API_KEY (or
    // another catalog env var) set, config.apiKey would be that key, and
    // sending it as a Cookie: header would still get a 302 from CodeMie.
    if (keyName != null) {
      final stored = config.secureKeys?.read(keyName);
      if (stored != null && stored.isNotEmpty) return stored;
    }
    // Back-compat for tests/old entries that have no keyName: accept the
    // apiKey only when it looks like a cookie (k=v[;...]), not a raw API key.
    final fallback = config.apiKey;
    if (_looksLikeCookieHeader(fallback)) return fallback;
    return null;
  }

  void _applyCodeMieCookieAuth(CustomProviderEntry entry, String cookie) {
    final model = agent.state.model;
    apiKey = cookie;
    explicitToken = true;
    streamFunction = catalogStreamFunction(
      entry.spec.kind,
      '',
      providerName: entry.name,
    );
    agent.streamFunction = streamFunction;
    agent.state.model = Model(
      id: model.id,
      name: model.name,
      api: model.api,
      provider: model.provider,
      baseUrl: model.baseUrl,
      reasoning: model.reasoning,
      input: model.input,
      cost: model.cost,
      contextWindow: model.contextWindow,
      maxTokens: model.maxTokens,
      headers: {
        ...codeMieRequestHeaders,
        'cookie': cookie,
        codeMieProjectHeader: ?entry.project,
      },
      compat: model.compat,
      maxImages: model.maxImages,
    );
  }

  /// Post-SSO guided setup: fetch and pick a project, then fetch and pick
  /// a model. Returns the (project, modelId) pair — a null modelId is a
  /// cancel. A re-login ([currentModelId] set) leads the project picker
  /// with a keep-current row; picking it skips the model fetch entirely
  /// so the working pair stays untouched (issue #1809 AC2).
  Future<StringStringPair> codemiePickProjectAndModel(
    String apiBase,
    String cookie, {
    String? currentProject,
    String? currentModelId,
    required String providerName,
  }) async {
    final project = await _codemiePickProject(
      apiBase,
      cookie: cookie,
      currentProject: currentProject,
      currentModelId: currentModelId,
      providerName: providerName,
    );
    if (project == _codeMieKeepCurrent) {
      return (currentProject, currentModelId);
    }
    return (
      project,
      await codemiePickModel(
        apiBase,
        cookie,
        providerName: providerName,
        // The just-picked project scopes the list (issue #1941).
        project: project,
      ),
    );
  }

  /// Step 1 of the guided setup: fetch and pick a CodeMie project. Auth is
  /// the SSO [cookie], or the JWT Bearer [jwtToken] on the JWT path. A
  /// FAILED fetch is loud (issue #1809 AC3): the warning names the error,
  /// the entry keeps [currentProject], and the flow moves on to the model
  /// step. A genuinely empty project list skips the picker silently.
  Future<String?> _codemiePickProject(
    String apiBase, {
    String? cookie,
    String? jwtToken,
    String? currentProject,
    String? currentModelId,
    required String providerName,
  }) async {
    // [providerName] keys the `providers:` `network:` proxy gate (issue
    // #1921) — the fetch rides the same bound client as the chat stream.
    io.writeln('fetching CodeMie projects...');
    final List<String> projects;
    try {
      projects = jwtToken != null
          ? await fetchCodeMieProjectsWithJwt(
              apiBase,
              jwtToken,
              client: modelFetchClient(providerName),
            )
          : await fetchCodeMieProjects(
              apiBase,
              cookie!,
              client: modelFetchClient(providerName),
            );
    } catch (e) {
      io.writeln(
        tuiWarning(
          'CodeMie projects fetch failed: $e — skipping project selection',
        ),
      );
      return currentProject;
    }
    if (projects.isEmpty) return currentProject;
    return _pickCodeMieProject(
      projects,
      currentProject: currentProject,
      currentModelId: currentModelId,
    );
  }

  /// Offers the project picker. On a re-login ([currentModelId] set) the
  /// list leads with a keep-current row returning [_codeMieKeepCurrent];
  /// a real pick prints the selection and returns the project name
  /// (persisted + applied since #1809 — no longer informational).
  Future<String?> _pickCodeMieProject(
    List<String> projects, {
    String? currentProject,
    String? currentModelId,
  }) async {
    final projectPick = await pickOption('CodeMie project', [
      if (currentModelId != null)
        (
          _codeMieKeepCurrent,
          currentProject != null
              ? 'keep current project/model'
              : 'keep current model',
          [
            if (currentProject != null) 'project: $currentProject',
            'model: $currentModelId',
          ].join(' · '),
        ),
      for (final p in projects) (p, p, ''),
    ]);
    if (projectPick != null && projectPick != _codeMieKeepCurrent) {
      io.writeln('selected project: $projectPick');
    }
    return projectPick;
  }
} // extension on AgentCli
