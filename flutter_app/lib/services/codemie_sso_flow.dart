// l10n:ignore-file — SSO flow screens — en-only by design (EPAM-internal tooling)
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;

import 'package:fa/services/agent_service.dart';
import 'package:fa/services/codemie_sso_flow_steps.dart';
import 'package:fa/services/last_connection.dart';
import 'package:fa/services/provider_auth_surface.dart';
import 'package:fa/services/relay/ext_runtime.dart';
import 'package:fa/ui/screens/codemie_sso_pickers.dart';
import 'package:fa/ui/screens/codemie_sso_webview.dart';
import 'package:fa_ui/fa_ui.dart';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';

/// Runs the full CodeMie SSO flow:
///
/// **macOS** — a local callback server is started on a random port (the
/// port is baked into the SSO login URL), the system browser is opened so
/// the user authenticates with real cookies/passwords, and the redirect to
/// `http://localhost:<port>/?token=...` is caught by the server. This
/// mirrors the CLI flow and gives the best UX (password manager, saved
/// sessions). The macOS sandbox's `network.server` entitlement covers it.
///
/// **iOS** — a system-browser auth session (`ASWebAuthenticationSession`
/// via the `fah/web_auth_session` channel): it shares Safari's WebAuthn /
/// passkey support (Face ID), which an embedded WKWebView cannot offer
/// without a `webcredentials` associated-domain relationship with the IdP.
/// The session intercepts the `http://localhost:<port>/?token=...` redirect
/// by its `http` scheme. When the session cannot start, the flow falls back
/// to the in-app WebView ([CodeMieSsoWebViewPage]), which intercepts the
/// same redirect via its `NavigationDelegate`.
///
/// After SSO completes on either platform, the flow continues with model
/// selection and provider/connection setup:
/// 1. Fetches available models from the CodeMie API and shows a picker.
/// 2. Saves the org as a [CustomProvider] (or updates an existing one —
///    re-login keeps the model) and stores the cookie as the provider key.
/// 3. Reconfigures [service] with the new connection (cookie auth via
///    `model.headers`, no Bearer key) and persists it as the last connection.
///
/// Returns `true` when the flow completed and the service was reconfigured,
/// `false` when the user cancelled at any step.
///
/// The per-surface hops and the credential assembly live in
/// `codemie_sso_flow_steps.dart` (issue #476); this function only sequences
/// the steps.
Future<bool> runCodemieSsoFlow({
  required BuildContext context,
  required ProviderRegistry registry,
  required AgentService? service,
  required LastConnectionStore lastConnectionStore,
  String orgUrl = defaultCodeMieBaseUrl,
  // Injectable hop seams (tests); production passes the defaults.
  Future<CodeMieBrowserCredentials?> Function(
    BuildContext,
    String orgUrl, {
    http.Client? probeClient,
  })?
  authenticate,
  Future<List<String>> Function(String apiBase, String cookie)? fetchProjects,
  Future<List<String>> Function(String baseUrl, String cookie)? fetchModels,
  // gh-2795 AC3: injected transport for the both-forms `/v1/user`
  // acceptance probe (tests pass a fake http.Client; production null).
  http.Client? probeClient,
}) async {
  // Issue #586: the caller's context belongs to the transcript's owning
  // surface (the chat sheet) — an incoming LLM message rebuilds the list
  // mid-flow and disposes that context, so the re-auth prompt surfaces
  // (project/model pickers, webview) never appear or the pick is thrown
  // away right after the auth sheet flashed. Anchor the flow on the ROOT
  // navigator instead: it outlives every transcript rebuild, so the
  // prompt stays up until the user acts.
  final flowContext = Navigator.of(context, rootNavigator: true).context;
  // The web build cannot run the loopback callback server — but INSIDE
  // the extension it never needs one: the app page may open the login
  // tab and fetch with the browser jar (`chrome.tabs` + `credentials:
  // 'include'`, no CORS under host permissions). The redirect
  // interception is a desktop/mobile-only concern.
  if (kIsWeb) {
    return _webSignin(
      context: flowContext,
      registry: registry,
      service: service,
      lastConnectionStore: lastConnectionStore,
      orgUrl: orgUrl,
    );
  }

  // ── Step 1: SSO ─────────────────────────────────────────────────────
  final credentials = await (authenticate ?? _authenticate)(
    flowContext,
    orgUrl,
    probeClient: probeClient,
  );
  if (credentials == null || !flowContext.mounted) {
    return false; // cancelled / timed out
  }

  return _completeSignIn(
    context: flowContext,
    registry: registry,
    service: service,
    lastConnectionStore: lastConnectionStore,
    orgUrl: orgUrl,
    credentials: credentials,
    fetchProjects: fetchProjects,
    fetchModels: fetchModels,
  );
}

Future<bool> _webSignin({
  required BuildContext context,
  required ProviderRegistry registry,
  required AgentService? service,
  required LastConnectionStore lastConnectionStore,
  required String orgUrl,
}) async {
  if (isExtensionHost()) {
    return extensionCookieCodeMieSignin(
      context: context,
      registry: registry,
      service: service,
      lastConnectionStore: lastConnectionStore,
      orgUrl: orgUrl,
    );
  }
  if (context.mounted) {
    showFahErrorSnack(
      context,
      'CodeMie sign-in needs the desktop or mobile app '
      '(a localhost callback server), or the browser extension '
      '(cookie sign-in). Use a key-based provider in the plain '
      'web build.',
    );
  }
  return false;
}

/// The per-surface SSO hop (Step 1): resolved through the shared platform
/// matrix (`resolveProviderAuthSurface`, issue #861) — macOS the CLI flow
/// (local server + system browser), iOS the system auth session with the
/// in-app WebView as the fallback, every other platform the in-app
/// WebView directly.
Future<CodeMieBrowserCredentials?> _authenticate(
  BuildContext context,
  String orgUrl, {
  http.Client? probeClient,
}) async {
  final surface = resolveProviderAuthSurface(
    provider: ProviderAuthId.codemie,
    isMacOS: Platform.isMacOS,
    isIOS: Platform.isIOS,
    isWeb: kIsWeb,
  );
  if (surface.primary == ProviderAuthSurfaceKind.systemBrowserLoopback) {
    return desktopCodeMieSso(context, orgUrl);
  }
  return _nonLoopbackCodeMieSso(
    context,
    orgUrl,
    surface.primary,
    probeClient: probeClient,
  );
}

/// The two remaining surfaces (gh-1848 split): iOS the system auth
/// session with the in-app WebView as the fallback, every other platform
/// the in-app WebView directly.
Future<CodeMieBrowserCredentials?> _nonLoopbackCodeMieSso(
  BuildContext context,
  String orgUrl,
  ProviderAuthSurfaceKind primary, {
  http.Client? probeClient,
}) {
  switch (primary) {
    case ProviderAuthSurfaceKind.systemAuthSession:
      return _iosSso(context, orgUrl, probeClient: probeClient);
    case _:
      return _webViewSso(context, orgUrl, probeClient: probeClient);
  }
}

/// iOS: the system auth session first; when the session cannot even start
/// (`sessionUnavailable`), falls back to the in-app WebView (no passkeys,
/// but password login works).
Future<CodeMieBrowserCredentials?> _iosSso(
  BuildContext context,
  String orgUrl, {
  http.Client? probeClient,
}) async {
  final session = await systemAuthSessionCodeMieSso(
    orgUrl,
    probeClient: probeClient,
  );
  if (!session.sessionUnavailable) return session.credentials;
  if (!context.mounted) return null;
  return _webViewSso(context, orgUrl, probeClient: probeClient);
}

/// The in-app WebView hop: intercepts `http://localhost:<port>/?token=...`
/// via its `NavigationDelegate`.
Future<CodeMieBrowserCredentials?> _webViewSso(
  BuildContext context,
  String orgUrl, {
  http.Client? probeClient,
}) {
  return Navigator.of(context).push<CodeMieBrowserCredentials?>(
    MaterialPageRoute(
      builder: (_) =>
          CodeMieSsoWebViewPage(orgUrl: orgUrl, probeClient: probeClient),
    ),
  );
}

/// Steps 2-4 after a successful SSO: the informational project picker, the
/// model pick (fresh login MUST pick; re-login keeps the current model
/// unless the user switches), then the shared save + connect assembly.
Future<bool> _completeSignIn({
  required BuildContext context,
  required ProviderRegistry registry,
  required AgentService? service,
  required LastConnectionStore lastConnectionStore,
  required String orgUrl,
  required CodeMieBrowserCredentials credentials,
  Future<List<String>> Function(String apiBase, String cookie)? fetchProjects,
  Future<List<String>> Function(String baseUrl, String cookie)? fetchModels,
}) async {
  final baseUrl = '${credentials.apiUrl}/v1';
  // gh-2795: the browser login may mint a cookie jar OR a Bearer JWT.
  // The JWT rides the saved key and the Bearer restore path; the cookie
  // keeps the Cookie-header model headers. Never both at once.
  final isJwt = credentials is CodeMieJwtCredentials;
  final credential = switch (credentials) {
    CodeMieJwtCredentials(:final jwtToken) => jwtToken,
    CodeMieCookieCredentials(:final authToken) => authToken,
  };

  // Check for an existing provider (re-login keeps the same model).
  final existing = registry.providers
      .where((p) => p.baseUrl == baseUrl)
      .firstOrNull;

  if (!await _projectStep(
    context,
    credentials,
    credential: credential,
    fetchProjects: fetchProjects,
  )) {
    return false;
  }

  final models =
      await (fetchModels ??
          (isJwt
              ? fetchCodeMieModelsWithJwtLenient
              : fetchCodeMieModelsLenient))(baseUrl, credential);

  if (!context.mounted) return false;

  final modelId = await resolveCodeMieModelId(
    models: models,
    current: existing?.modelId,
    pick: (models, {preselected, allowCancel = false}) =>
        showCodeMieModelPicker(
          context,
          models,
          preselected: preselected,
          allowCancel: allowCancel,
        ),
  );
  if (modelId == null || !context.mounted) return false;

  // Issue #977: the CLI-parity name step. The user names the connection
  // (existing entry's name on a re-login, the org host otherwise); a
  // different name on the same org mints a SECOND account entry instead of
  // overwriting the first. Cancel falls back to the prefill — the SSO
  // credentials are already minted (the CLI's OAuth/SSO convention).
  final suggestedName = existing?.name ?? codeMieHostFromUrl(orgUrl);
  final name =
      await showCodeMieNamePrompt(
        context,
        registry: registry,
        baseUrl: baseUrl,
        initial: suggestedName,
      ) ??
      suggestedName;
  // Landing by NAME (the CLI registry's `add`-replaces-on-name-clash rule):
  // the entry carrying the chosen name on this endpoint is the update
  // target — a kept prefill re-logins in place, a fresh name adds.
  final target = registry.byName(name);
  final existingByName = (target != null && target.baseUrl == baseUrl)
      ? target
      : null;

  await saveCodemieConnection(
    registry: registry,
    service: service,
    lastConnectionStore: lastConnectionStore,
    orgUrl: orgUrl,
    baseUrl: baseUrl,
    modelId: modelId,
    key: credential,
    name: name,
    existing: existingByName,
  );
  return true;
}

/// Fetches the projects and shows the informational picker (network errors
/// skip it entirely). Returns false when the flow must abort (unmounted).
Future<bool> _projectStep(
  BuildContext context,
  CodeMieBrowserCredentials credentials, {
  required String credential,
  Future<List<String>> Function(String apiBase, String cookie)? fetchProjects,
}) async {
  final projects =
      await (fetchProjects ??
          (credentials is CodeMieJwtCredentials
              ? fetchCodeMieProjectsWithJwtLenient
              : fetchCodeMieProjectsLenient))(credentials.apiUrl, credential);
  if (!context.mounted) return false;
  if (projects.isNotEmpty) {
    await showCodeMieProjectPicker(context, projects);
    if (!context.mounted) return false;
  }
  return true;
}
