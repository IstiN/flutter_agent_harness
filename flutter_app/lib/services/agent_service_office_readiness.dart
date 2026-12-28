// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

// Office-ready gating for the outlook.* consumer surface (gh-2653).
//
// The shared [OfficeReadinessCoordinator] — one per memoized Office bridge,
// shared with every `AgentService.clone()` — owns the pending / retrying /
// ready / unavailable machine. This extension owns the SERVICE side:
//
// - the family registers ONLY on real readiness (never pre-ready — AC4:
//   pending parents and clones carry no Outlook registry entry, no
//   `AgentState.tools` entry, no provider-schema entry);
// - the ready transition installs all three canonical tools exactly once
//   into the live registry and re-applies availability + prompt + snapshot
//   (AC5), honoring the user's persisted toggle (E7);
// - pending/unavailable states publish content-free notes (Settings reason
//   + agent-facing prompt suffix) instead of #2639's misleading
//   "available in the Outlook add-in host only";
// - the explicit Retry gesture stays single-flight inside the coordinator;
//   the service never starts attempts on its own (AC6).
library;

import 'dart:async';

import 'package:fa_office_agent/fa_office_agent.dart';
import 'package:flutter/foundation.dart';

import 'agent_service.dart';
import 'app_log.dart';

/// Per-service readiness watch, so [AgentService.dispose] can detach.
final _officeWatchSubs = Expando<StreamSubscription<OfficeReadinessState>>();

/// Per-service UI pulse (gh-2653 review round 3): the readiness watch
/// mutates availability WITHOUT a user toggle, so no
/// `AgentService.notifyListeners()` fires — the Settings section would
/// keep the stale row until the next unrelated notify. This tiny own
/// ChangeNotifier pulses on every watch application; the section listens
/// to it alongside the service. Owning the notifier HERE (not a wrapper
/// on the service) keeps `agent_service.dart` at its gh-2462 line
/// baseline and keeps the `@protected notifyListeners` calls inside
/// their own class.
final _officeUiPulses = Expando<OfficeReadinessUiPulse>();

/// A one-way UI pulse for the office readiness watch (round 3): the
/// section rebuilds on it, nothing else.
final class OfficeReadinessUiPulse extends ChangeNotifier {
  void pulse() => notifyListeners();
}

/// The availability-table id the readiness machine gates — the Settings
/// Retry control lives on THIS family's row only (review round 2).
const officeReadinessGatedToolId = 'outlook';

/// Content-free readiness diagnostics (gh-2680): the machine-checkable
/// answer to the owner-report ambiguity "no outlook.* tools at all" —
/// which cannot distinguish a never-ready Office.js handshake from a
/// missed late-install transition. Carries the coordinator stage
/// (`pending`/`retrying`/`ready`/`unavailable`), the bounded-attempts
/// counter, and whether the gate actually ADOPTED the outlook family —
/// so `ready` + `installed == false` (ready-without-registry-install) is
/// observable instead of silent. Counts, stage names, and tool names
/// only — never keys, mail content, attachment bytes, or arguments.
final class OfficeReadinessDiagnostics {
  const OfficeReadinessDiagnostics({
    required this.stage,
    required this.installed,
    required this.attemptsStarted,
  });

  /// The shared coordinator's current state.
  final OfficeReadinessState stage;

  /// Whether the availability gate adopted the outlook family (its late
  /// install ran). Independent of the user's toggle — a persisted
  /// `outlook: false` hides the tools but never reads as "not installed".
  final bool installed;

  /// Content-free count of bounded handshake attempts started.
  final int attemptsStarted;

  /// The gh-2680 mismatch: the handshake reached `ready` but the live
  /// registry install never landed for this service. Detectable (and
  /// self-healable via `reconcileOfficeSurface`) instead of silent.
  bool get readyWithoutInstall =>
      stage == OfficeReadinessState.ready && !installed;

  /// Whether the explicit Retry gesture applies right now.
  bool get retryAvailable => stage == OfficeReadinessState.unavailable;
}

/// The agent-facing content-free status note, or null when the host is not
/// office-bound or the surface is ready. Tool names and coded guidance
/// only — never keys, mail content, attachment bytes, or arguments.
String? officeReadinessPromptNote(OfficeApi? api) {
  if (api == null) return null;
  final coordinator = OfficeReadinessCoordinator.forApi(api);
  if (coordinator.isReady) return null;
  return switch (coordinator.state) {
    OfficeReadinessState.pending || OfficeReadinessState.retrying =>
      '## Office host status\n'
          'The Office (Outlook add-in) host is starting. The `outlook.*` mail '
          'tools are NOT available in this session yet — do not attempt mail '
          'reads. If the user asks for mail, say Office is still loading.',
    OfficeReadinessState.unavailable =>
      '## Office host status\n'
          'The Office host never became ready, so the `outlook.*` mail tools '
          'are unavailable in this session — do not attempt mail reads. Tell '
          'the user they can use the Retry control for the outlook tools in '
          'Settings → Tools to start a new attempt.',
    OfficeReadinessState.ready => null,
  };
}

/// The Settings-row absent reason for a non-ready Office bridge (content
/// free, actionable); null once ready.
String? officeReadinessAbsentReason(OfficeApi? api) {
  if (api == null) return null;
  final coordinator = OfficeReadinessCoordinator.forApi(api);
  if (coordinator.isReady) return null;
  return switch (coordinator.state) {
    OfficeReadinessState.pending ||
    OfficeReadinessState.retrying => officeReadinessPendingNote,
    OfficeReadinessState.unavailable => officeReadinessUnavailableNote,
    OfficeReadinessState.ready => null,
  };
}

extension AgentServiceOfficeReadiness on AgentService {
  /// Whether the Settings Retry control applies right now: the host is
  /// office-bound and the bridge is `unavailable` — the only state whose
  /// note invites the gesture (pending/retrying are in-flight, ready is
  /// done). Drives the button's visibility in the Tools section.
  bool get officeReadinessRetryAvailable {
    final api = officeApi;
    if (api == null) return false;
    return OfficeReadinessCoordinator.forApi(api).state ==
        OfficeReadinessState.unavailable;
  }

  /// The Settings Retry gesture: starts ONE new bounded attempt through
  /// the shared coordinator (single-flight inside it — pending/retrying/
  /// ready/disposed return false). The service's `changes` watch re-applies
  /// availability on every resulting transition: `retrying` swaps the
  /// note to the pending copy, `ready` installs the family, a repeated
  /// failure returns to `unavailable` with the Retry control back.
  bool retryOfficeReadiness() {
    final api = officeApi;
    if (api == null) return false;
    return OfficeReadinessCoordinator.forApi(api).retry();
  }

  /// The UI pulse for this service's readiness watch, or null when the
  /// host is not office-bound (the section then listens to the service
  /// alone). See [OfficeReadinessUiPulse].
  ChangeNotifier? get officeReadinessUiPulse {
    if (officeApi == null) return null;
    return _officeUiPulses[this] ??= OfficeReadinessUiPulse();
  }

  /// Attaches this service to the bridge's shared readiness machine.
  /// Idempotent per service. The coordinator observes the SAME memoized
  /// handshake the early boot started (issue #202) — nothing here delays
  /// or blocks boot.
  void attachOfficeReadiness() {
    final api = officeApi;
    if (api == null) return;
    if (_officeWatchSubs[this] != null) return;
    final coordinator = OfficeReadinessCoordinator.forApi(api);
    coordinator.start();
    // Pre-ready at build time: publish the honest note (the misleading
    // host-absence reason must not show inside the Outlook host).
    if (!coordinator.isReady) {
      toolsAvailability.setAbsentReasonOverride(
        'outlook',
        officeReadinessAbsentReason(api),
      );
    }
    _officeWatchSubs[this] = coordinator.changes.listen((state) {
      if (disposed) return;
      if (state == OfficeReadinessState.ready) {
        _installOfficeSurface(api);
      } else {
        toolsAvailability.setAbsentReasonOverride(
          'outlook',
          officeReadinessAbsentReason(api),
        );
      }
      _logReadiness(api, 'transition');
      // The row/notes moved without a user toggle — pulse the listening
      // Settings surface (the Retry UX is live: tap → retrying note →
      // ready installs, or back to unavailable with the control).
      (_officeUiPulses[this] ??= OfficeReadinessUiPulse()).pulse();
    });
    // A service built after the handshake already fired rides no
    // broadcast (the ready event is gone) — reconcile covers both this
    // build-time path and any earlier missed transition (gh-2680).
    reconcileOfficeSurface();
    _logReadiness(api, 'attach');
  }

  /// Content-free readiness diagnostics for THIS service (gh-2680), or
  /// null outside the office host. Purely observational — never starts
  /// attempts, never installs.
  OfficeReadinessDiagnostics? get officeReadinessDiagnostics {
    final api = officeApi;
    if (api == null) return null;
    final coordinator = OfficeReadinessCoordinator.forApi(api);
    return OfficeReadinessDiagnostics(
      stage: coordinator.state,
      installed: toolsAvailability.hasLateFamily(officeReadinessGatedToolId),
      attemptsStarted: coordinator.attemptsStarted,
    );
  }

  /// The service-aware agent-facing status note (gh-2680): identical to
  /// [officeReadinessPromptNote] for pending/retrying/unavailable, but
  /// additionally names the transient `ready-without-registry-install`
  /// mismatch instead of falling silent — the model gets "installing…",
  /// never a lying "unavailable" and never a bare missing surface.
  String? officeReadinessServicePromptNote() {
    final api = officeApi;
    if (api == null) return null;
    final coordinator = OfficeReadinessCoordinator.forApi(api);
    if (!coordinator.isReady) return officeReadinessPromptNote(api);
    // gh-2837: the first compose runs mid-construction, before the
    // availability gate (a `late` field) exists — a clone built after the
    // handshake hit LateInitializationError here. The watch attaches only
    // after the gate is assigned, so no watch yet means "installing"; the
    // install's rebuildPrompt recomposes this note once it lands.
    if (_officeWatchSubs[this] == null ||
        !toolsAvailability.hasLateFamily(officeReadinessGatedToolId)) {
      return '## Office host status\n$officeReadinessInstallingNote';
    }
    return null;
  }

  /// Self-heal for the gh-2680 mismatch (gh-2680): when the shared
  /// coordinator already reached `ready` but this service's gate never
  /// adopted the outlook family (a watch that detached before the
  /// transition, or any other missed late-install path), install the
  /// family NOW — the same live session, no restart, no new handshake
  /// (zero automatic retries stays intact: reconcile never observes).
  /// Idempotent; honors the persisted `outlook: false` toggle through the
  /// regular gate apply.
  void reconcileOfficeSurface() {
    final api = officeApi;
    if (api == null || disposed) return;
    final coordinator = OfficeReadinessCoordinator.forApi(api);
    if (!coordinator.isReady) return;
    if (toolsAvailability.hasLateFamily(officeReadinessGatedToolId)) return;
    _installOfficeSurface(api);
    // The self-heal must close the trail it exists to fix: without this
    // line the last word on the deployed pane would stay
    // `attach stage=ready … installed=false` even though the install
    // landed a moment later (gh-2680 review: reconcile self-heal).
    _logReadiness(api, 'reconcile');
  }

  /// Content-free readiness log line (gh-2680): stage + bounded-attempts
  /// count + install status only — the deployed pane's diagnostic trail
  /// for "which stage failed and did the install land". Never keys, mail
  /// content, attachment bytes, or arguments.
  void _logReadiness(OfficeApi api, String event) {
    final coordinator = OfficeReadinessCoordinator.forApi(api);
    final line =
        '$event stage=${coordinator.state.name} '
        'attempts=${coordinator.attemptsStarted} '
        'installed=${toolsAvailability.hasLateFamily(officeReadinessGatedToolId)}';
    AppLog.i('office-readiness', line);
    // logs/app.log is no longer persisted into the web sandbox envelope
    // (diagnostic appends must not re-encode it), so the content-free
    // beacon also goes to the console, where the Office E2E reads it.
    // debugPrintThrottled bypasses the AppLog tee (no duplicate line).
    debugPrintThrottled('[office-readiness] $line');
  }

  /// Installs the outlook.* family exactly once (per-tool contains-guard)
  /// and moves availability + prompt + agent tool snapshot in one apply.
  void _installOfficeSurface(OfficeApi api) {
    toolsAvailability.registerLateTools(outlookTools(api));
    toolsAvailability.setAbsentReasonOverride('outlook', null);
  }

  /// Detaches the readiness watch (called from [AgentService.dispose]).
  void cancelOfficeReadinessWatch() {
    _officeWatchSubs[this]?.cancel();
    _officeWatchSubs[this] = null;
  }
}
