// l10n:ignore-file — SSO flow screens — en-only by design (EPAM-internal tooling)
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:url_launcher/url_launcher.dart' as url_launcher;

import 'package:fa/services/agent_service.dart';
import 'package:fa/services/codemie_extension_signin.dart';
import 'package:fa/services/last_connection.dart';
import 'package:fa/services/provider_auth_surface.dart';
import 'package:fa/services/relay/ext_runtime.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_agent_harness/io.dart'
    if (dart.library.html) 'package:fa/services/oauth_cli_flow_stubs.dart';
import 'package:fa/ui/screens/codemie_sso_pickers.dart';
import 'package:fa_ui/fa_ui.dart';

typedef CredentialsSessionUnavailable = ({
  CodeMieBrowserCredentials? credentials,
  bool sessionUnavailable,
});

/// The per-surface sign-in hops of the CodeMie SSO flow (issue #476): the
/// macOS CLI flow, the iOS `ASWebAuthenticationSession`, the extension
/// cookie branch, and the credential assembly they all share. Each step is
/// a small public unit so the flow function stays pure sequencing and the
/// reauth semantics stay byte-equal and testable.

/// Extracts the host name from [url] for the provider display name.
String codeMieHostFromUrl(String url) {
  final uri = Uri.tryParse(url);
  if (uri != null && uri.host.isNotEmpty) {
    final port = uri.port;
    final defaultPort = uri.scheme == 'https' ? 443 : 80;
    return port != 0 && port != defaultPort ? '${uri.host}:$port' : uri.host;
  }
  return 'codemie';
}

/// The CLI-parity provider-name step (issue #977, `_askConnectProviderName`):
/// a dialog prefilled with [initial] — the existing entry's name on a
/// re-login, the org host otherwise — asking what to call this CodeMie
/// connection. A name already used by an entry on a DIFFERENT endpoint is
/// rejected inline (two providers cannot share a name); a name free, or
/// belonging to an entry on this very endpoint (the re-login / second
/// account shape), is returned.
///
/// Returns the resolved name, or null on cancel — the caller substitutes
/// [initial] (SSO credentials are already minted at this point, so a cancel
/// must not abort the connect; the CLI does the same for OAuth/SSO flows).
Future<String?> showCodeMieNamePrompt(
  BuildContext context, {
  required ProviderRegistry registry,
  required String baseUrl,
  required String initial,
}) {
  return showDialog<String>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _CodeMieNamePromptDialog(
      registry: registry,
      baseUrl: baseUrl,
      initial: initial,
    ),
  );
}

/// The name-prompt dialog body: a [StatefulWidget] owning its text
/// controller (created in [initState], disposed with the dialog — the
/// [CodeMieModelPickerPage] precedent) so a route rebuild never mints a
/// fresh controller under a half-typed name.
class _CodeMieNamePromptDialog extends StatefulWidget {
  const _CodeMieNamePromptDialog({
    required this.registry,
    required this.baseUrl,
    required this.initial,
  });

  final ProviderRegistry registry;
  final String baseUrl;
  final String initial;

  @override
  State<_CodeMieNamePromptDialog> createState() =>
      _CodeMieNamePromptDialogState();
}

class _CodeMieNamePromptDialogState extends State<_CodeMieNamePromptDialog> {
  late final TextEditingController _nameController;
  var _error = '';

  @override
  void initState() {
    super.initState();
    _nameController = TextEditingController(text: widget.initial);
  }

  @override
  void dispose() {
    _nameController.dispose();
    super.dispose();
  }

  void _submit() {
    final name = _nameController.text.trim();
    if (name.isEmpty) {
      // Empty = keep the suggested name (the CLI's bare Enter).
      Navigator.of(context).pop(widget.initial);
      return;
    }
    final clash = widget.registry.byName(name);
    if (clash != null && clash.baseUrl != widget.baseUrl) {
      setState(
        () => _error =
            'Name "$name" is already used by ${clash.baseUrl} — '
            'pick another name',
      );
      return;
    }
    Navigator.of(context).pop(name);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Name this CodeMie connection'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            controller: _nameController,
            autofocus: true,
            onSubmitted: (_) => _submit(),
            decoration: const InputDecoration(labelText: 'Provider name'),
          ),
          if (_error.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(
              _error,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ],
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(onPressed: _submit, child: const Text('Continue')),
      ],
    );
  }
}

/// Nulls out an empty string — an empty pick means "cancel", not ''.
String? nonEmptyCodeMieId(String? id) => (id == null || id.isEmpty) ? null : id;

/// A model pick over the fetched models: returns the chosen id, or null
/// when the user cancelled. The service layer injects the real picker;
/// tests inject fakes.
typedef CodeMieModelPick =
    Future<String?> Function(
      List<String> models, {
      String? preselected,
      bool allowCancel,
    });

/// Resolves the model id for the SSO connection: a fresh login MUST pick a
/// model (an empty or cancelled pick aborts the flow); a re-login keeps the
/// current model unless the user actively switches (that picker is
/// cancellable — dismissing it keeps [current]).
Future<String?> resolveCodeMieModelId({
  required List<String> models,
  required String? current,
  required CodeMieModelPick pick,
}) async {
  if (current != null && current.isNotEmpty) {
    final switched = await pick(
      models,
      preselected: current,
      allowCancel: true,
    );
    return nonEmptyCodeMieId(switched) ?? current;
  }
  return nonEmptyCodeMieId(await pick(models, preselected: current));
}

/// Fetches the CodeMie projects; a network error yields an empty list —
/// the flow then skips the informational picker.
Future<List<String>> fetchCodeMieProjectsLenient(
  String apiBase,
  String cookie,
) async {
  try {
    return await fetchCodeMieProjects(apiBase, cookie);
  } on Object {
    return const [];
  }
}

/// Fetches the model ids for the picker; a network error yields an empty
/// list (the user can type a model id manually).
Future<List<String>> fetchCodeMieModelsLenient(
  String apiBase,
  String cookie,
) async {
  try {
    return await fetchCodeMieModels(apiBase, cookie);
  } on Object {
    return const [];
  }
}

/// The JWT Bearer twin of [fetchCodeMieProjectsLenient] (gh-2795): a
/// JWT-only browser login fetches its project list Bearer-authenticated.
Future<List<String>> fetchCodeMieProjectsWithJwtLenient(
  String apiBase,
  String jwtToken,
) async {
  try {
    return await fetchCodeMieProjectsWithJwt(apiBase, jwtToken);
  } on Object {
    return const [];
  }
}

/// The JWT Bearer twin of [fetchCodeMieModelsLenient] (gh-2795).
Future<List<String>> fetchCodeMieModelsWithJwtLenient(
  String apiBase,
  String jwtToken,
) async {
  try {
    return await fetchCodeMieModelsWithJwt(apiBase, jwtToken);
  } on Object {
    return const [];
  }
}

/// Saves the org as a [CustomProvider] (or updates the existing one) and
/// reconfigures [service], then persists the last connection.
///
/// [name] is the CLI-parity display name (issue #977): the name step's
/// resolved value — the existing entry's name on a re-login, a fresh name
/// for a second account on the same org, the org host otherwise. It is
/// honored on BOTH branches: the update branch keeps [existing]'s id but
/// takes [name] (the caller's explicit resolution wins over the
/// pre-resolved entry), the add branch mints an entry under it.
///
/// The credential-assembly contract (gh-2795): [key] is either the session
/// cookie string (cookie SSO surfaces, cookie-only web) or the RAW Bearer
/// JWT (JWT sign-ins — consumed as `Authorization: Bearer` through the
/// key, classified by [isCodeMieJwtToken] in `toModel()`/`streamFunctionFor`).
/// The extension branch passes the EMPTY string (cookie-jar auth rides the
/// service worker's fetch; a bearer key never exists there).
Future<void> saveCodemieConnection({
  required ProviderRegistry registry,
  required AgentService? service,
  required LastConnectionStore lastConnectionStore,
  required String orgUrl,
  required String baseUrl,
  required String modelId,
  required String key,
  required String name,
  CustomProvider? existing,
}) async {
  if (existing != null) {
    final updated = CustomProvider(
      id: existing.id,
      name: name,
      baseUrl: baseUrl,
      modelId: modelId,
    );
    await registry.update(updated);
    registry.rememberKey(updated.id, key);
  } else {
    final provider = await registry.add(
      name: name,
      baseUrl: baseUrl,
      modelId: modelId,
    );
    registry.rememberKey(provider.id, key);
  }

  final config = AgentConfig(
    providerKind: 'openai-completions',
    modelId: modelId,
    baseUrl: baseUrl,
    apiKey: key,
  );
  // A null service (first-run onboarding) skips the live reconfigure —
  // the persisted last connection is picked up by the boot auto-connect.
  if (service != null) {
    await service.reconfigure(config);
    // Issue #623: the transcript may still show the auth-expired card
    // this sign-in just fixed — resolve it, or the user is offered a
    // re-authorize for a session that is already refreshed.
    service.resolveAuthExpiredCards();
  }
  await lastConnectionStore.saveFromConfig(config);
}

/// Non-blocking status hint for the desktop sign-in: the system browser is
/// about to open. The context might come from a dialog that was popped (the
/// preset picker) — [showFahSnack] no-ops without a messenger, so the flow
/// never crashes on the cosmetic hint.
void showCodeMieBrowserHint(BuildContext context) {
  showFahSnack(
    context,
    'Opening browser for CodeMie sign-in…',
    duration: const Duration(seconds: 3),
  );
}

/// macOS desktop SSO: starts a local callback server, opens the system
/// browser (so the user gets their real cookies and password manager), and
/// waits for the CodeMie redirect to `http://localhost:<port>/?token=...`.
///
/// Returns `null` if the browser could not be opened or the callback timed
/// out / was cancelled.
Future<CodeMieBrowserCredentials?> desktopCodeMieSso(
  BuildContext context,
  String orgUrl,
) {
  showCodeMieBrowserHint(context);
  return runCodeMieSsoCliFlow(
    codeMieUrl: orgUrl,
    onStatus: (msg) => debugPrint('[CodeMie SSO] $msg'),
    // Desktop host: always launch — the CLI's headless auto-detect must
    // not gate the flow here (gh-1450).
    shouldOpenBrowserFn: () => true,
    openBrowserFn: (url) async {
      return url_launcher.launchUrl(
        Uri.parse(url),
        mode: url_launcher.LaunchMode.externalApplication,
      );
    },
  );
}

/// iOS SSO via a system-browser auth session. Unlike the embedded WKWebView,
/// `ASWebAuthenticationSession` runs the page in a Safari-grade context, so
/// the IdP can offer WebAuthn / passkey (Face ID) sign-in.
///
/// The session's redirect completes through the LOCAL SERVER, not through
/// scheme interception: the flow passes no `callbackScheme`, and the
/// final `http://localhost:<port>/?token=...` redirect loads the REAL
/// loopback callback server (same as the desktop flow — iOS allows
/// loopback binds); the session sheet is then dismissed programmatically
/// via the channel's `cancel`. (Platform note, reconciled with the AIIN
/// flow: `ASWebAuthenticationSession` scheme interception DOES fire for
/// `http` today — Apple-deprecated — which is the leg the AIIN mobile
/// flow rides; CodeMie simply does not need it.)
///
/// Returns the decoded credentials, or a record with [sessionUnavailable]
/// set when the session could not even start (the caller falls back to the
/// in-app WebView). `null` credentials with `sessionUnavailable == false`
/// means the user cancelled or the callback carried no usable token.
Future<CredentialsSessionUnavailable> systemAuthSessionCodeMieSso(
  String orgUrl, {
  http.Client? probeClient,
}) async {
  final server = CodeMieSsoCallbackServer();
  final int port;
  try {
    port = await server.start();
  } on Object catch (error) {
    debugPrint('[CodeMie SSO] loopback callback server failed: $error');
    return (credentials: null, sessionUnavailable: true);
  }
  final ssoUrl = buildCodeMieSsoUrl(orgUrl, port);
  var sessionFailed = false;
  // No callbackScheme: the token arrives through the local server, the
  // session future completes only on cancel/dismiss.
  unawaited(
    systemAuthSessionChannel
        .invokeMethod<String>('authenticate', {'url': ssoUrl})
        .then((_) => server.close()) // user cancelled the sheet
        .onError((Object error, _) {
          debugPrint('[CodeMie SSO] auth session failed: $error');
          sessionFailed = true;
          return server.close();
        }),
  );
  final token = await server.waitForToken();
  // Dismiss the sheet (shows the "Authorized" page only for a split second).
  unawaited(
    systemAuthSessionChannel
        .invokeMethod<void>('cancel')
        .onError((_, _) => null),
  );
  if (sessionFailed) {
    return (credentials: null, sessionUnavailable: true);
  }
  final usableToken = nonEmptyCodeMieId(token);
  if (usableToken == null) {
    return (credentials: null, sessionUnavailable: false); // cancelled
  }
  try {
    return (
      credentials: await decodeCodeMieSsoCredentials(
        usableToken,
        orgUrl,
        probeClient: probeClient,
      ),
      sessionUnavailable: false,
    );
  } on Object {
    return (credentials: null, sessionUnavailable: false);
  }
}

/// Decodes the callback token into typed session credentials (gh-2795):
/// the shared callback parser accepts the cookie jar and/or an
/// `authorization` JWT (optional `Bearer ` prefix stripped). Resolution
/// follows the ONE upstream contract for every host (gh-2795 review —
/// AC3 is not CLI-scoped): a JWT-only callback is request-free; a
/// cookie-only callback is request-free; when BOTH forms arrive the
/// cookies are offered only after the bounded `/v1/user` acceptance
/// check with redirects disabled — a rejection selects the live JWT, a
/// network failure keeps the cookie offer. Throws on a malformed token
/// or a callback carrying neither form.
///
/// [probeClient] injects the acceptance-check transport (tests pass a
/// fake `http.Client` to stay deterministic); production passes null —
/// the resolver builds and owns a throwaway client.
Future<CodeMieBrowserCredentials> decodeCodeMieSsoCredentials(
  String token,
  String orgUrl, {
  http.Client? probeClient,
}) async {
  final callback = decodeCodeMieBrowserCallback(token);
  return resolveCodeMieBrowserCredentials(
    cookies: callback.cookies,
    authorization: callback.authorization,
    apiUrl: codeMieApiBase(orgUrl),
    client: probeClient,
  );
}

/// The extension-host branch of the CodeMie sign-in: no SSO redirect and
/// no key — the login page opens in a normal browser tab, the cookie jar
/// is shared with the extension, and the app page's fetch
/// (`credentials: 'include'`) polls the models endpoint until the session
/// lands. The saved provider keeps an EMPTY key: the service worker's
/// streaming fetch carries the jar; a bearer key never exists.
///
/// Tests inject [pollSession] and [pickModel] fakes (the browser/extension
/// hops are untestable outside a real extension host).
Future<bool> extensionCookieCodeMieSignin({
  required BuildContext context,
  required ProviderRegistry registry,
  required AgentService? service,
  required LastConnectionStore lastConnectionStore,
  required String orgUrl,
  Future<List<String>?> Function({
    required String orgUrl,
    required bool Function() cancelled,
  })?
  pollSession,
  CodeMieModelPick? pickModel,
}) async {
  final apiBase = codeMieApiBase(orgUrl);
  final baseUrl = '$apiBase/v1';

  // A cancellable wait — the dialog carries only the story and the
  // Cancel button; the poll below owns the actual waiting.
  var cancelled = false;
  if (context.mounted) {
    _showExtensionWaitDialog(context, () => cancelled = true);
  }

  final models = await (pollSession ?? _pollExtensionSession)(
    orgUrl: orgUrl,
    cancelled: () => cancelled,
  );
  if (context.mounted) _popExtensionWaitDialog(context);

  if (models == null) {
    if (context.mounted) _snackExtensionNotCompleted(context);
    return false;
  }

  if (!context.mounted) return false;

  return _completeExtensionSignin(
    context: context,
    registry: registry,
    service: service,
    lastConnectionStore: lastConnectionStore,
    orgUrl: orgUrl,
    baseUrl: baseUrl,
    models: models,
    pickModel: pickModel,
  );
}

/// The post-poll half of the extension branch: the model pick (a re-login
/// keeps the same model pre-selected; either way the flow REQUIRES a
/// confirmed pick — unlike the SSO surfaces) and the keyless save+connect.
///
/// The update target is resolved by NAME (the entry the save will carry —
/// the org host), never first-by-URL: after the SSO name step (issue #977)
/// several accounts may share one CodeMie endpoint, and a first-by-URL
/// pick would refresh an arbitrary account. A host-named entry on a
/// DIFFERENT endpoint is a genuine clash — the branch aborts with a clean
/// error instead of minting a duplicate name.
Future<bool> _completeExtensionSignin({
  required BuildContext context,
  required ProviderRegistry registry,
  required AgentService? service,
  required LastConnectionStore lastConnectionStore,
  required String orgUrl,
  required String baseUrl,
  required List<String> models,
  CodeMieModelPick? pickModel,
}) async {
  // The entry this re-login lands on: the one carrying the save's display
  // name on this endpoint (deterministic — names are unique post-#977).
  final suggestedName = codeMieHostFromUrl(orgUrl);
  final byName = registry.byName(suggestedName);
  if (byName != null && byName.baseUrl != baseUrl) {
    if (context.mounted) {
      showFahErrorSnack(
        context,
        'Provider name "$suggestedName" is already used by '
        '${byName.baseUrl} — rename that provider in Settings first',
      );
    }
    return false;
  }
  final existing = byName;
  final chosenModel = await (pickModel ?? _uiModelPick(context))(
    models,
    preselected: existing?.modelId,
  );
  final modelId = nonEmptyCodeMieId(chosenModel);
  if (modelId == null || !context.mounted) return false;

  await saveCodemieConnection(
    registry: registry,
    service: service,
    lastConnectionStore: lastConnectionStore,
    orgUrl: orgUrl,
    baseUrl: baseUrl,
    modelId: modelId,
    key: '', // cookie-jar auth — a bearer key never exists here
    name: existing?.name ?? suggestedName,
    existing: existing,
  );
  return true;
}

/// The default model pick: the shared quick-filter picker page.
CodeMieModelPick _uiModelPick(BuildContext context) {
  return (models, {preselected, allowCancel = false}) => showCodeMieModelPicker(
    context,
    models,
    preselected: preselected,
    allowCancel: allowCancel,
  );
}

void _showExtensionWaitDialog(BuildContext context, VoidCallback onCancel) {
  unawaited(
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => AlertDialog(
        title: const Text('CodeMie cookie sign-in'),
        content: const Text(
          'A browser tab with the CodeMie login page is opening. '
          'Sign in there — this dialog closes the moment the session '
          'lands (the extension shares the browser cookie jar).',
        ),
        actions: [
          TextButton(
            onPressed: () {
              onCancel();
              Navigator.of(dialogContext).pop();
            },
            child: const Text('Cancel'),
          ),
        ],
      ),
    ),
  );
}

void _popExtensionWaitDialog(BuildContext context) {
  final navigator = Navigator.of(context);
  if (navigator.canPop()) navigator.pop(); // the wait dialog
}

void _snackExtensionNotCompleted(BuildContext context) {
  showFahErrorSnack(
    context,
    'CodeMie sign-in did not complete — no live session appeared '
    'within the wait window (or it was cancelled). Try again.',
  );
}

/// Polls for the extension session: opens the login tab in a normal browser
/// page and fetches the models endpoint with the shared cookie jar until a
/// live session answers. Returns null when the wait was cancelled or timed
/// out.
Future<List<String>?> _pollExtensionSession({
  required String orgUrl,
  required bool Function() cancelled,
}) {
  return pollCodeMieSignIn(
    probe: () async {
      final result = await extFetchString(
        '${codeMieApiBase(orgUrl)}/v1/llm_models?include_all=true',
      );
      if (result == null) throw StateError('not an extension host');
      return result;
    },
    openLoginPage: () {
      unawaited(extOpenTab('$orgUrl/login'));
    },
    cancelled: cancelled,
  );
}
