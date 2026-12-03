import 'package:meta/meta.dart';
import 'dart:async';
import 'dart:io';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_agent_harness/io.dart';
import 'package:yaml/yaml.dart' as yaml;
// The ONLY place the core CLI imports the hub client package: downstream
// forks that want a different or no hub client patch this import and the
// 'hub' case in `builtInPlugin`.
import 'package:fa_hub_client/fa_hub_client.dart' show HubPlugin;
import 'fah_hub_plugin.dart';
import 'hub_fabric_repository.dart';
import 'fah_util.dart';

typedef PluginsConfigHubFabricHubHost = ({
  List<FahPlugin> plugins,
  Map<String, dynamic> config,
  HubFabricRepository? hubFabric,
  HubPluginHost? hubHost,
});

/// The adapter KINDS whose stream path does not read the model-carried
/// `thinkingLevel` (issue #734 E1 boot note). gh-1426 wired the
/// openai-completions family (openai-completions/minimax/zai/aiin),
/// google, and anthropic; dial/copilot/chatgpt-codex keep their own
/// options and still carry-but-never-send a declared level.
@internal
const thinkingUnwiredAdapterKinds = {'dial', 'copilot', 'chatgpt-codex'};

/// The capability resolver's loud notes for the booted model (gh-1426):
/// gate drops (E3), endpoint divergences (E1), catalog-miss warnings (E4)
/// — a pin the resolver dropped or overrode is never silent at boot.
/// Roles-chain models carry the same notes on the Model; the /model-edit
/// status surface renders them there. (Own function so the `runApp`
/// census stays byte-stable — see crap4dart.yaml's baseline contract.)
@internal
void printCapabilityBootNotes(Model model, void Function(String) write) {
  for (final note in model.capabilityNotes) {
    write('note: $note');
  }
}

/// Internal: shared across the fah facade files.
@internal
Model buildModel(
  CliArgs args, {
  List<String>? input,
  String? thinkingLevel,
  int? contextWindow,
  int? maxTokens,
}) {
  return buildCliDefaultModel(
    args.provider,
    modelId: args.model,
    baseUrl: args.baseUrl,
    input: input,
    thinkingLevel: thinkingLevel,
    contextWindow: contextWindow,
    maxTokens: maxTokens,
  );
}

/// Built-in plugins available via `--plugin <name>` or `.fah/packages.yaml`.
/// [hubPlugin] is the process's single hub client instance — the same one
/// the settings-hub DAP / Hub flow reads its snapshot through. When
/// [fabricDeliversMail] is set the hub-backed messaging repository owns
/// hub mail delivery and the plugin host registers no separate inbox.
@internal
FahPlugin? builtInPlugin(
  String name,
  HubPlugin hubPlugin, {
  required bool fabricDeliversMail,
  Map<String, String>? dapEnvironment,
  SecretRedactor? secretRedactor,
  RedactionPipeline? redactionPipeline,
}) {
  return switch (name) {
    'hub' => HubPluginHost(
      hubPlugin,
      environment: dapEnvironment,
      fabricDeliversMail: fabricDeliversMail,
      secretRedactor: secretRedactor,
      redactionPipeline: redactionPipeline,
    ),
    'inspect_image' => const InspectImagePlugin(),
    'transcribe_audio' => const TranscribeAudioPlugin(),
    _ => null,
  };
}

/// Loads project-level TTSR rules from `.fah/rules.yaml` when it exists
/// (omp's project rule locations, reduced: one file, rules only — TTSR
/// settings stay in `~/.fah/config.yaml`). Returns null when absent.
List<TtsrRule>? _loadProjectTtsrRules(String cwd) {
  final file = File('$cwd/.fah/rules.yaml');
  if (!file.existsSync()) return null;
  try {
    final doc = yaml.loadYaml(file.readAsStringSync());
    return TtsrConfig.rulesFromYaml(doc, sourcePath: '.fah/rules.yaml');
  } on ConfigException catch (error) {
    fail('invalid .fah/rules.yaml: ${error.message}');
  } on Object catch (error) {
    fail('failed to parse .fah/rules.yaml: $error');
  }
}

/// Merges user-level TTSR config (`~/.fah/config.yaml`) with project rules:
/// project rules register first and win name clashes (the manager dedupes
/// by name, first wins). Settings come from the user config.
@internal
TtsrConfig? resolveTtsr(CliConfig saved, String cwd) {
  final projectRules = _loadProjectTtsrRules(cwd) ?? const <TtsrRule>[];
  final user = saved.ttsr;
  if (projectRules.isEmpty) return user;
  return TtsrConfig(
    settings: user?.settings ?? TtsrSettings.defaultSettings,
    rules: [...projectRules, ...user?.rules ?? const <TtsrRule>[]],
  );
}

/// Resolves the enabled plugins and their `.fah/packages.yaml` config
/// (the loader lives in `lib/src/plugins/packages_config.dart`). A parse
/// failure is a hard startup error. With the hub plugin enabled AND DAP
/// unlocked (`DAP_MASTER_SECRET` — the plugin's own kill switch) AND the
/// `fabric.hub` kill switch not off (issue #304 E6), the returned
/// [HubFabricRepository] becomes the messaging fabric's hub layer
/// (issue #27) and the plugin host skips its separate inbox.
/// Internal: shared across the fah facade files.
@internal
Future<PluginsConfigHubFabricHubHost> resolvePlugins(
  CliArgs args,
  ExecutionEnv env,
  HubPlugin hubPlugin,
  Map<String, String> dapEnvironment, {
  bool fabricHubAllowed = true,
  SecretRedactor? secretRedactor,
  RedactionPipeline? redactionPipeline,
}) async {
  final Map<String, dynamic> config;
  try {
    config = await loadPackagesConfig(env);
  } on ConfigException catch (error) {
    fail(error.message);
  }
  final enabled = resolveEnabledPlugins(args.plugins, config);
  // gh-1825: the hub layer no longer requires DAP_MASTER_SECRET —
  // enrolled, name-bound credentials (/network join) make the hub
  // usable too, and the layer resolves the host's ACTIVE repository
  // lazily, so a runtime join starts routing without a restart.
  // Without it, agent_message could not address #channels at all and
  // hub peer mail dead-dropped into file inboxes.
  final hubEnabled = hubFabricWired(
    hubPluginEnabled: enabled.contains('hub'),
    fabricHubAllowed: fabricHubAllowed,
  );
  final hubFabric = hubEnabled
      ? HubFabricRepository(
          hubPlugin,
          repositoryResolver: HubPluginHost.activeRepositoryFor,
          publicChannelChecker: HubPluginHost.publicChannelFor,
          privateKeyMissingChecker: HubPluginHost.privateChannelKeyMissing,
          channelLister: HubPluginHost.joinedChannelsFor,
        )
      : null;
  final plugins = <FahPlugin>[];
  HubPluginHost? hubHost;
  for (final name in enabled) {
    final plugin = builtInPlugin(
      name,
      hubPlugin,
      fabricDeliversMail: hubFabric != null,
      dapEnvironment: dapEnvironment,
      secretRedactor: secretRedactor,
      redactionPipeline: redactionPipeline,
    );
    if (plugin == null) fail('unknown plugin: $name');
    if (plugin is HubPluginHost) hubHost = plugin;
    plugins.add(plugin);
  }
  return (
    plugins: plugins,
    config: config,
    hubFabric: hubFabric,
    hubHost: hubHost,
  );
}
