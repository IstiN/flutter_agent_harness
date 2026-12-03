// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';

import 'package:flutter/widgets.dart' show VoidCallback;
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:fa_ui/fa_ui.dart' show modelsDispatchHintForEntry;

import 'package:fa/services/analytics.dart';

/// The provider editor's endpoint model quick-select: fetches the
/// endpoint's model list through the core [fetchModelsForEndpoint] dispatch
/// (DIAL deployments, the CodeMie marker, the bundled Codex catalog, the
/// Copilot token exchange, else plain OpenAI `/models`) with a 400 ms
/// debounce on endpoint/key edits and a stale-response guard. Silent on
/// failure — free-text entry always works, the field just loses its
/// suggestions; a bundled-catalog answer drives the field's provenance
/// note. Extracted from the settings form's state (settings.dart line
/// budget, issue #771 review).
final class EndpointModelsController {
  /// Creates the controller. The form wires its state in: [mutate] wraps
  /// the form's `setState` (mounted-guarded), the value callbacks read the
  /// live endpoint fields, [identityKind] surfaces the selected registry
  /// entry's persisted provider identity, [fetchEnabled] gates on-device
  /// presets (no endpoint to fetch), and [overrideFetcher] is the test
  /// seam winning over the dispatch. [storedCredential] (gh-2597)
  /// resolves the selected entry's secure-store credential when the field
  /// text is empty — the restarted-app scenario — and the resolved value
  /// rides ONLY the fetch call (never the field, never logs, never
  /// controller state); [entryRequiresKey] gates the `no-credential`
  /// branch (a keyless-by-design entry keeps fetching with the empty
  /// key); [project] is the entry's recorded CodeMie project (AC6,
  /// `x-codemie-project`).
  EndpointModelsController({
    required this.mutate,
    required this.baseUrl,
    required this.apiKey,
    required this.identityKind,
    required this.fetchEnabled,
    required this.overrideFetcher,
    this.storedCredential,
    this.entryRequiresKey,
    this.project,
  });

  final void Function(VoidCallback fn) mutate;
  final String Function() baseUrl;
  final String Function() apiKey;
  final String? Function() identityKind;
  final bool Function() fetchEnabled;
  final ModelsEndpointFetcher? Function() overrideFetcher;

  /// Resolves the selected entry's stored credential (the secure-store
  /// read the boot hydration uses). Consulted ONLY when the field text is
  /// empty; null on registries without a secure backend and in tests.
  final Future<String?> Function()? storedCredential;

  /// Whether the selected entry PERSISTED a key (`requiresKey`): the
  /// gate between "fetch with the empty key" (keyless-by-design) and the
  /// named `no-credential` answer (a keyed entry whose store item is
  /// gone).
  final bool Function()? entryRequiresKey;

  /// The selected entry's recorded CodeMie project, riding the dispatch
  /// as `x-codemie-project` (issue #1941). Null without a recorded
  /// project — every app entry today.
  final String? Function()? project;

  /// The endpoint's `/models` ids feeding the model field's quick select.
  /// Free text always stays valid (the field is a RawAutocomplete).
  List<String> models = const [];

  /// Endpoint-reported per-model limits (see [parseModelsResponse]),
  /// applied to the [AgentConfig] at connect — same source of truth as the
  /// CLI's auto-correction instead of the hardcoded defaults.
  Map<String, int> contextWindows = const {};
  Map<String, int> maxTokens = const {};

  /// Endpoint-reported per-model input modalities (gh-2466): the endpoint's
  /// word about image input, consulted before the id heuristic — the AIN
  /// gateway lists ids the heuristic cannot see (`mistralai/mistral-large-4-0`
  /// is text+image). Empty when the fetcher is overridden (tests) or the
  /// endpoint reports none.
  Map<String, List<String>> inputModalities = const {};
  bool loading = false;

  /// Whether the model list answered from the bundled offline catalog (the
  /// live fetch failed) — drives the field's provenance note.
  bool fromBundledCatalog = false;

  /// WHY the endpoint answered no models (gh-1990) — the named failure
  /// branch from the fetch report (token exchange / HTTP status / filter
  /// counts, plus the remediation hint). Null when models were listed or
  /// the dialect had nothing to name. The field renders it instead of a
  /// bare empty quick-select — including alongside a KEPT stale list
  /// (E1: a named failure never silently blanks a previous answer).
  String? emptyReason;

  /// WHERE the listing credential came from (gh-2597): «via the stored
  /// credential · models: N» when the fetch authorized with the resolved
  /// secure-store credential — the key field stays empty the whole time.
  /// Null on session-key fetches (today's path, provenance-free) and
  /// after a failed re-fetch.
  String? fetchProvenance;

  /// Stale-response guard: bumped per fetch, only the latest applies.
  var _generation = 0;
  Timer? _debounce;

  /// Debounced refetch of the endpoint's model list.
  void schedule() {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 400), () {
      unawaited(fetch());
    });
  }

  /// Fetches the endpoint's model list through the core dispatch, hinted
  /// by the selected entry's persisted identity over URL matching. The
  /// report API (gh-1990) carries the empty-answer reason for the field.
  ///
  /// Credential precedence (gh-2597): the field text (a session key)
  /// wins; when it is empty, the injected [storedCredential] resolver
  /// answers and its value is passed ONLY into the fetch call. An empty
  /// resolver answer on an entry that requires a key names
  /// `no-credential` without a fetch at all.
  Future<void> fetch() async {
    if (!fetchEnabled()) return;
    final endpointUrl = baseUrl().trim();
    if (endpointUrl.isEmpty) return;
    final generation = ++_generation;
    mutate(() => loading = true);
    var bundled = false;
    var viaStored = false;
    String? noCredential;
    String? reason;
    try {
      var key = apiKey().trim();
      if (key.isEmpty && storedCredential != null) {
        String stored;
        try {
          stored = (await storedCredential!())?.trim() ?? '';
        } on Object {
          // E10: a locked/failed store read is a missing credential —
          // never a crashed settings screen.
          stored = '';
        }
        if (stored.isNotEmpty) {
          key = stored;
          viaStored = true;
        } else if (entryRequiresKey?.call() ?? false) {
          noCredential =
              'no-credential: the saved entry\'s key does not '
              'resolve on this device — add the key again or re-run the '
              'connect flow';
        }
      }
      if (noCredential != null) {
        if (generation != _generation) return;
        mutate(() {
          models = const [];
          contextWindows = const {};
          maxTokens = const {};
          inputModalities = const {};
          fromBundledCatalog = false;
          fetchProvenance = null;
          emptyReason = noCredential;
        });
        return;
      }
      final override = overrideFetcher();
      final report = override != null
          ? ModelsFetchReport(info: await override(endpointUrl, apiKey: key))
          : await fetchModelsForEndpointReport(
              endpointUrl,
              apiKey: key,
              provider: modelsDispatchHintForEntry(identityKind(), endpointUrl),
              project: project?.call(),
              onBundledFallback: () => bundled = true,
            );
      if (generation != _generation) return;
      final (ids, windows, caps, modalities) = report.info;
      // reasonText joins the remediation hint (gh-1990) — the one-line
      // user-facing form; null exactly when the dialect named nothing.
      reason = report.diagnostic == null ? null : report.reasonText;
      // E1: a NAMED failure never silently blanks a previously listed
      // answer — the stale list stays and the reason note explains it.
      final keepStale =
          ids.isEmpty &&
          reason != null &&
          (report.diagnostic?.pathFailed ?? false) &&
          models.isNotEmpty;
      mutate(() {
        if (!keepStale) {
          models = ids;
          contextWindows = windows;
          maxTokens = caps;
          inputModalities = modalities;
        }
        fromBundledCatalog = bundled;
        fetchProvenance = viaStored && !keepStale && ids.isNotEmpty
            ? 'via the stored credential · '
                  '${report.note ?? 'models: ${ids.length}'}'
            : null;
        emptyReason = ids.isEmpty ? reason : null;
      });
      AppAnalytics.instance.modelsFetchResult(ids.length, fromBundled: bundled);
    } on Object {
      if (generation != _generation) return;
      mutate(() {
        models = const [];
        contextWindows = const {};
        maxTokens = const {};
        inputModalities = const {};
        fromBundledCatalog = false;
        fetchProvenance = null;
        emptyReason = null;
      });
    } finally {
      if (generation == _generation) mutate(() => loading = false);
    }
  }

  /// Cancels the pending debounce timer.
  void dispose() {
    _debounce?.cancel();
  }
}
