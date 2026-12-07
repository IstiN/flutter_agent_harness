/// The GitHub Copilot provider branch of `/provider`: connects an account
/// (device flow or a pasted GitHub token), saves it as a named registry
/// entry, and refreshes its OAuth token. A facade library importing
/// `agent_cli.dart`, so the extension reaches the class's public/@internal
/// surface with no other change.
library;

import 'dart:async';

import 'package:meta/meta.dart';

import '../model_roles/provider_catalog.dart';
import '../providers/copilot_device_flow.dart';
import '../providers/copilot_oauth.dart';
import '../providers/models_for_endpoint.dart';

import 'custom_providers.dart';

import 'agent_cli.dart';

extension ProviderCopilotAuth on AgentCli {
  /// The `/provider copilot` branch: connects a GitHub Copilot account
  /// (device flow, or pasting an existing GitHub token) and saves it as a
  /// named registry entry. Returns true when the command targeted the flow.
  /// Internal: shared across the agent_cli facade files.
  @internal
  bool startCopilotArg(List<String> args) {
    if (args.first != copilotDispatchHint) return false;
    if (args.length > 1) {
      io.writeln('usage: /provider copilot');
      return true;
    }
    unawaited(handleCopilotConnectCommand());
    return true;
  }

  /// Runs the Copilot connect flow with the shared flow gate (the REPL
  /// keeps reading lines so the flow's prompts get answered).
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> handleCopilotConnectCommand() async {
    if (providerFlowActive) return;
    providerFlowActive = true;
    try {
      await _runCopilotConnectCommand();
    } finally {
      providerFlowActive = false;
      promptLineBuffer.clear();
    }
  }

  Future<void> _runCopilotConnectCommand() async {
    final registry = config.customProviders;
    // Existing Copilot accounts first: pick one, or add another (goal:
    // multi-account is not an option).
    final accounts = [
      for (final entry in registry?.entries ?? const <CustomProviderEntry>[])
        if (entry.apiType == copilotDispatchHint) entry,
    ];
    if (accounts.isNotEmpty) {
      final choice = await pickOption('Copilot account', [
        for (final entry in accounts)
          (entry.name, entry.name, '${entry.baseUrl} · ${entry.modelId}'),
        (
          'add',
          'add another account',
          'connect a GitHub account (device flow or paste a token)',
        ),
      ]);
      if (choice == null) {
        io.writeln('Copilot connect cancelled');
        return;
      }
      if (choice != 'add') {
        await switchToSavedProvider(registry!.find(choice)!);
        return;
      }
    }

    final githubToken = await _askCopilotGithubToken();
    if (githubToken == null) return;
    await _applyCopilotCredentials(githubToken);
  }

  /// The sign-in step: the GitHub device flow, or pasting an existing
  /// token (the always-available fallback — the device flow can be
  /// rejected server-side, or the host has no browser). Null = cancelled.
  Future<String?> _askCopilotGithubToken() async {
    final mode = await pickOption('Copilot sign-in', [
      (
        'device',
        'GitHub device flow',
        'open github.com/login/device and enter the shown code',
      ),
      (
        'paste',
        'paste an existing GitHub token',
        'works when the device flow is unavailable (headless, CI)',
      ),
    ]);
    if (mode == null) {
      io.writeln('Copilot connect cancelled');
      return null;
    }
    if (mode == 'paste') {
      while (true) {
        final typed = await askLine('GitHub token: ', secret: true);
        final token = typed?.trim();
        if (token == null || token.isEmpty) {
          io.writeln('Copilot connect cancelled');
          return null;
        }
        // Official Copilot CLI docs (2026-09): classic ghp_ PATs are NOT
        // a supported Copilot credential — reject at paste time instead
        // of an exchange failure later.
        if (isClassicGitHubPat(token)) {
          io.writeln(
            'classic personal access tokens (ghp_…) are not supported by '
            'GitHub Copilot. Use the GitHub device flow, or a fine-grained '
            'PAT (github_pat_…) with the "Copilot Requests" permission.',
          );
          continue;
        }
        // Fine-grained PAT: fa uses it DIRECTLY against the Copilot API
        // (PAT mode, gh-1606 — same as the official Copilot CLI; the
        // token exchange is never called). It still needs the "Copilot
        // Requests" permission, and the device flow stays the
        // recommended default.
        if (isFineGrainedGitHubPat(token)) {
          io.writeln(
            'fine-grained PAT detected: fa uses it directly against the '
            'Copilot API (no token exchange — same as the official '
            'Copilot CLI). It must carry the "Copilot Requests" '
            'permission (github.com/settings/personal-access-tokens → '
            'edit → Permissions); the GitHub device flow stays the '
            'recommended default.',
          );
        }
        return token;
      }
    }
    try {
      return await (config.copilotDeviceFlowFn ?? _defaultCopilotDeviceFlow)(
        clientId: _copilotClientIdOverride(),
        onStatus: io.writeln,
      );
    } on CopilotDeviceFlowError catch (error) {
      io.writeln('Copilot device flow failed: ${error.message}');
      return null;
    } on Object catch (error) {
      io.writeln('Copilot device flow failed: $error');
      return null;
    }
  }

  /// The FA_COPILOT_CLIENT_ID override, or null for the pinned VS Code
  /// Copilot client id.
  String? _copilotClientIdOverride() {
    final value = config.envVarValue?.call('FA_COPILOT_CLIENT_ID');
    return value == null || value.isEmpty ? null : value;
  }

  /// The production device flow: request a device code, show it, poll.
  Future<String> _defaultCopilotDeviceFlow({
    String? clientId,
    void Function(String status)? onStatus,
  }) async {
    final id = clientId ?? copilotDeviceClientId;
    final grant = await requestCopilotDeviceGrant(clientId: id);
    onStatus?.call(
      'open ${grant.verificationUri} and enter the code: ${grant.userCode}',
    );
    return pollCopilotDeviceGrant(
      grant: grant,
      clientId: id,
      delay: (d) => Future<void>.delayed(d),
      onStatus: onStatus,
    );
  }

  /// Applies a connected GitHub token: resolve the login, name the entry
  /// (default `copilot-<login>`), pick the plan (base URL), store the
  /// token under the entry-scoped key, register, and switch.
  Future<void> _applyCopilotCredentials(String githubToken) async {
    final spec = providerCatalog['copilot']!;
    final String login;
    try {
      login = await (config.copilotUserFn ?? _defaultCopilotUser)(githubToken);
    } on Object catch (error) {
      io.writeln('could not resolve the GitHub account: $error');
      return;
    }

    // The default entry name IS the account identity: re-running the flow
    // for the same login reuses that entry (and its key slot), so only
    // that account's token is renewed.
    final fallback = 'copilot-$login';
    // An existing COPILOT entry under the same name is the re-auth target,
    // not a clash (the plan — and so the URL — isn't known yet).
    final name =
        await askConnectProviderName(
          fallback,
          allowClash: (entry) => entry.apiType == copilotDispatchHint,
        ) ??
        fallback;

    final baseUrl = await _copilotAskAccountType();
    if (baseUrl == null) {
      io.writeln('Copilot connect cancelled');
      return;
    }

    final registry = config.customProviders;
    final keyName =
        registry?.find(name)?.keyName ??
        CustomProviderRegistry.copilotEntryKeyName(name);
    await storeProviderToken(spec, baseUrl, githubToken, keyName: keyName);
    // Surface the token-exchange failure NOW: the /models dialect below
    // swallows errors into an empty list, which would drop the user into
    // manual model entry with no hint why (fine-grained PAT, no Copilot
    // plan on the account, dead network — live finding 2026-09). One
    // cheap GET; the model fetch exchanges again. A fine-grained PAT
    // skips this entirely (PAT mode): GitHub 404s every PAT exchange,
    // and the /models fetch below validates it against the Copilot API
    // directly.
    if (!isFineGrainedGitHubPat(githubToken)) {
      try {
        await fetchCopilotApiToken(
          githubToken: githubToken,
          client: modelFetchClient(copilotDispatchHint),
        );
      } on CopilotAuthException catch (error) {
        io.writeln('warning: ${error.message}');
        io.writeln('continuing — pick or type the model id manually');
      }
    }
    // No provider carries a default model — the id comes from the live
    // /models list (user picks) or a manual entry. An EMPTY answer names
    // its branch now (gh-1990): the exchange status, the /models HTTP
    // status, or the filter counts — never a bare drop to manual entry.
    ModelsFetchReport? copilotReport;
    final ids = await fetchProviderModelIds(
      spec.name,
      baseUrl,
      githubToken,
      onCopilotReport: (report) => copilotReport = report,
    );
    if (ids.isEmpty) {
      if (copilotReport?.diagnostic != null) {
        // The canonical join (gh-1990 review round 2 — no hand-rolled
        // `message — hint` copy): reasonText appends the hint when
        // present, byte-identical to the inline ternary it replaces.
        io.writeln('no models: ${copilotReport!.reasonText}');
      } else if (isFineGrainedGitHubPat(githubToken)) {
        // PAT mode validates against the Copilot API HERE (no exchange):
        // a report-less empty answer is the dialect's collapse of EVERY
        // failure (rejected PAT, no granted models, transport error) —
        // soften the causes so a flaky network doesn't read as a token
        // problem (gh-1606 review).
        io.writeln(
          'note: the Copilot API returned no models for this PAT — it was '
          'rejected, granted nothing, or the request itself failed; check '
          'the "Copilot Requests" permission '
          '(github.com/settings/personal-access-tokens → edit → '
          'Permissions) and the account\'s Copilot seat',
        );
      }
    }
    final picked = ids.isNotEmpty
        ? await pickModelFromList(ids, title: 'Copilot model')
        : await manualModelId();
    if (picked == null) {
      io.writeln('Copilot connect cancelled');
      return;
    }
    registry?.add(
      CustomProviderEntry(
        name: name,
        apiType: copilotDispatchHint,
        baseUrl: baseUrl,
        modelId: picked,
        keyName: keyName,
      ),
    );
    activeCustomName = name;
    io.writeln('saved provider $name (listed in /provider)');
    await switchProvider(
      spec,
      baseUrl,
      picked,
      token: githubToken,
      tokenKeyName: keyName,
    );
  }

  /// The plan step (docs/goals/copilot_provider.md GetBaseURL): the three named
  /// Copilot hosts, or an explicit base URL for anything new/corporate.
  /// Null = cancelled.
  Future<String?> _copilotAskAccountType() async {
    final plan = await pickOption('Copilot plan', [
      ('individual', 'individual', copilotIndividualBaseUrl),
      ('business', 'business', copilotBusinessBaseUrl),
      ('enterprise', 'enterprise', copilotEnterpriseBaseUrl),
      (cubePickCustom, 'custom base URL', 'a corporate/new Copilot endpoint'),
    ]);
    return switch (plan) {
      null => null,
      'individual' => copilotIndividualBaseUrl,
      'business' => copilotBusinessBaseUrl,
      'enterprise' => copilotEnterpriseBaseUrl,
      _ => askLine(
        'Copilot API base URL: ',
      ).then((typed) => typed?.trim().isEmpty ?? true ? null : typed!.trim()),
    };
  }

  /// The production GitHub account lookup for a token.
  Future<String> _defaultCopilotUser(String githubToken) =>
      fetchGitHubLogin(githubToken: githubToken);
}
