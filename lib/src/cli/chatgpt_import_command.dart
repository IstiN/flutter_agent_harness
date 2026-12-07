/// The `/provider chatgpt import [path]` flow (issue #1704): adopts a
/// `codex login` session file into the same secure-store slot the OAuth
/// flow writes. Split from `provider_commands.dart` to keep that file
/// under the 2800-line gate. A facade library importing `agent_cli.dart`,
/// so the extension reaches the class's public/@internal surface.
library;

import 'package:meta/meta.dart';

import '../env/execution_env.dart';
import '../model_roles/provider_catalog.dart';
import '../providers/chatgpt_oauth.dart';

import 'agent_cli.dart';

extension ChatGptImportCommand on AgentCli {
  /// `/provider chatgpt import [path]`: reads a `codex login` session file
  /// (default `~/.codex/auth.json`) and applies it through the SAME
  /// storage/registry/switch path the OAuth flow uses — the imported blob
  /// lands in the entry's own secure-store slot and the session switches
  /// to the Codex backend at once (issue #1704).
  @internal
  Future<void> handleChatGptImportCommand(String? pathOption) async {
    if (providerFlowActive) return;
    providerFlowActive = true;
    try {
      final home = config.homeDir ?? config.env.cwd;
      final path = expandHomePath(
        pathOption ?? '$home/.codex/auth.json',
        home,
      );
      final String body;
      switch (await config.env.readTextFile(path)) {
        case Ok(:final value):
          body = value;
        case Err(:final error) when error.code == FileErrorCode.notFound:
          io.writeln(
            'codex CLI session not found at $path — run `codex login` '
            'first (or pass the path: /provider chatgpt import <path>)',
          );
          return;
        case Err(:final error):
          io.writeln('cannot read $path: $error');
          return;
      }
      final credentials = parseCodexAuthJson(body);
      if (credentials == null) {
        io.writeln(
          '$path is not a codex auth.json session (expected '
          '{"tokens": {access_token, refresh_token, id_token, ...}})',
        );
        return;
      }
      io.writeln('imported codex CLI session from $path');
      await applyChatGptOAuthCredentials(
        providerCatalog['chatgpt']!,
        credentials,
      );
    } finally {
      providerFlowActive = false;
      promptLineBuffer.clear();
    }
  }

  /// Expands a leading `~` to [home] (the import path operand).
  ///
  /// Internal: shared across the agent_cli facade files.
  @internal
  String expandHomePath(String path, String home) {
    if (path == '~') return home;
    if (path.startsWith('~/')) return '$home${path.substring(1)}';
    return path;
  }
}
