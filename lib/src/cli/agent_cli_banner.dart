/// The startup banner (`printBanner`) plus a thin delegate over the pure
/// [KeyStatusRenderer] (`_keyStatusLine`) and the media-key resolver
/// (`resolveMediaKey`). Split out of `agent_cli.dart` to keep that file
/// under the repo's 2800-line size gate (a facade library importing
/// `agent_cli.dart`).
library;

import 'package:meta/meta.dart';

import '../compaction/token_estimation.dart';
import '../model.dart';
import 'agent_cli.dart';
import 'tui_theme.dart';

/// Banner + key-status members of [AgentCli].
extension AgentCliBanner on AgentCli {
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> printBanner() async {
    final model = agent.state.model;
    final metadata = await session!.getMetadata();
    io.writeln(
      '${tuiFaMark()}'
      '${style.dim('v$version')}',
    );
    io.writeln(
      style.dim(
        'esc interrupt · ctrl+c clear · double ctrl+c exit · / commands · ! bash',
      ),
    );
    io.writeln(style.dim('Press /help to show full commands and resources.'));
    io.writeln('');
    io.writeln(style.bold('[Context]'));
    io.writeln('  ${env.cwd}');
    io.writeln('');
    io.writeln(style.bold('[Model]'));
    io.writeln('  ${model.id} (${model.api})');
    io.writeln('  endpoint: ${model.baseUrl}');
    final keyStatus = _keyStatusLine(model);
    if (keyStatus != null) {
      io.writeln(
        keyStatus.startsWith('key: no key set')
            ? '  ${tuiWarning(keyStatus)}'
            : '  $keyStatus',
      );
    }
    io.writeln('');
    io.writeln(style.bold('[Session]'));
    final sessionName = await session?.getSessionName();
    if (sessionName != null && sessionName.isNotEmpty) {
      io.writeln('  $sessionName');
    }
    io.writeln('  ${metadata.path}');
    // pi benchmark mode (issue #679, experimental design): the boot
    // prints the initial-context size so cross-mode runs are comparable —
    // the same chars/4 estimator pi uses (`token_estimation.dart`, ported
    // from pi-mono) over the composed system prompt plus any restored
    // messages. Default mode prints nothing (REG byte-parity).
    if (piActive) {
      final initialTokens =
          estimateStringTokens(agent.state.systemPrompt) +
          agent.state.messages.fold<int>(
            0,
            (total, message) => total + estimateTokens(message),
          );
      io.writeln(
        '  pi benchmark: initial context ~$initialTokens tokens '
        '(chars/4 est.)',
      );
    }
  }

  /// The banner's key-status line — delegates to [keyStatusView] (see
  /// [KeyStatusRenderer.keyStatusLine]).
  String? _keyStatusLine(Model model) => keyStatusView.keyStatusLine(model);

  /// Resolves a named secret (env first, then the secure store) for media
  /// slot `apiKeyName` overrides. Returns null when the name is unknown.
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<String?> resolveMediaKey(String name) async {
    final value = config.envVarValue?.call(name);
    if (value != null && value.isNotEmpty) return value;
    return config.secureKeys?.read(name);
  }
}
