// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

library;

/// The public bridge-contract types of the JS app engine (`jsr.fa.*`
/// handler signatures and the theme-pack bridge), extracted from
/// `js_app_engine.dart` so the engine library stays under the whole-tree
/// loc lens (crap4dart `loc`, aggregate parts).
///
/// The engine re-exports everything here, so importing
/// `package:fa/apps/js_app_engine.dart` keeps resolving every type.

typedef FaArgs = ({String fa, Map<String, Object?> args});
typedef StartEndAllDay = ({DateTime start, DateTime end, bool allDay});
typedef NameReason = ({String name, String reason});

/// One chat message for the `jsr.fa.llm.chat/stream` bridge calls; [role] is
/// `user`, `assistant`, or `system`.
typedef FaLlmMessage = ({String role, String content});

/// LLM completion used by the `jsr.fa.llm*` bridge calls. Receives the
/// conversation and resolves with the assistant's reply text. When [onDelta]
/// is given (the `llm.stream` call), it reports text deltas as they arrive.
typedef FaLlmHandler =
    Future<Object?> Function(
      List<FaLlmMessage> messages, {
      void Function(String delta)? onDelta,
    });

/// Handler for platform bridges still without a real backend (health
/// actions other than `health.summary`). Receives the action name
/// (`health.stepsToday`, …) and args.
typedef FaPlatformHandler =
    Future<Object?> Function(String action, Map<String, Object?> args);

/// Read source for the host's merged secrets (dotenv + saved keys) behind
/// the `jsr.fa.keys.list/get` bridge calls; returns a fresh name → value
/// map on every call.
typedef FaHostKeysSource = Map<String, String> Function();

/// Theme-pack bridge behind `jsr.fa.theme.list/current/apply` (issue #169).
/// The host implements it; the apply leg ALWAYS renders a consent prompt —
/// the security model is "declarative data + user consent per apply", so
/// the interface exposes no install, no uninstall, no raw color writes.
abstract interface class FaThemeBridge {
  /// The installed packs as `{id, name, version, hasWallpaper,
  /// contrastWarnings}` descriptors.
  Future<List<Map<String, Object?>>> listPacks();

  /// The active pack's descriptor, or null for the stock Fa look.
  Future<Map<String, Object?>?> currentPack();

  /// Applies one pack by id. An unknown id throws a StateError with
  /// actionable text; a user decline resolves `{applied: false,
  /// reason: 'denied'}`; a grant resolves `{applied: true, pack: ...}`.
  Future<Map<String, Object?>> applyPack(String id);
}
