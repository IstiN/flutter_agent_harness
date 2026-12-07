/// Web leg of the FaTuiController io seam: no-op members — the stub
/// controller has no live TUI (dart_tui/dart:ffi is VM-only).
///
/// Signature-parity mirror of `fa_tui_controller_io.dart` (the VM
/// extension). `agent_cli.dart` exports this stub on web via
///
/// ```dart
/// export 'fa_tui_controller_io_stub.dart'
///     if (dart.library.io) 'fa_tui_controller_io.dart';
/// ```
///
/// keeping `dart_tui` (and its `dart:ffi` chain) out of the web compile
/// graph. The stub [FaTuiController] carries instance no-ops for most of
/// these members already; the extension repeats them so the web surface
/// matches the VM extension exactly (members declared on the class win —
/// both are no-ops here).
library;

import 'package:meta/meta.dart';

import 'agent_hub_tui.dart';
import 'fa_tui_stub.dart';
import 'tui_prompt.dart';
import 'tui_repl.dart' show MenuItem;

extension FaTuiControllerIo on FaTuiController {
  // No output buffering on web: writes are dropped with the TUI absent.
  void sendOutput(String text, {bool newline = false}) {}

  /// Internal: shared across the fa_tui facade files.
  @internal
  void flushOutput() {}

  /// Test seam (gh-2094 AC2) — always closed on web (nothing is painted).
  @visibleForTesting
  bool get outputTailOpenForTest => false;

  void sendModelsRefresh() {}

  void sendThemeChanged() {}

  void openModelMenu() {}

  /// No-op on web: no picker host. See the VM extension's doc.
  void openPicker(
    String pickerId,
    String title,
    List<MenuItem> items, {
    String? initialKey,
  }) {}

  /// No-op on web: no agents-hub overlay. See the VM extension's doc.
  void pushHub(FaHubState state, {bool refreshOnly = false}) {}

  /// No-op on web: no agents-hub overlay.
  void closeHub() {}

  void sendQuit() {}

  /// No-op on web: no composer. See the VM extension's doc.
  void sendInputText(String text) {}

  /// No-op on web: no composer history. See the VM extension's doc.
  void setInputHistory(List<String> history) {}

  /// No-op on web: no replay anchor (issue #446 wave-14).
  void markReplayAnchor() {}

  /// Resolves `null` immediately on web: no interactive prompt zone is
  /// opened (the caller sees a cancelled prompt).
  Future<TuiPromptAnswer?> openPrompt(TuiPromptSpec spec) async => null;
}
