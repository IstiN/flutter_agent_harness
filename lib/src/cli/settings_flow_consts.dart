/// The settings-flow constants (issue #1995): the per-section menu keys,
/// status values, display labels, and provider-kind strings used by the
/// settings-hub parts (`settings_flow.dart` and siblings). Split out of
/// `settings_flow.dart` to keep that file under the repo's 2800-line size
/// gate. A facade library re-exported by `agent_cli.dart`, so every
/// agent_cli section sees them.
library;

/// The pick key that ends a settings menu — its status value, not the
/// row's display label.
/// Internal: shared across the agent_cli facade files.
const String menuDoneKey = 'done';

/// The display label of the [menuDoneKey] menu row.
/// Internal: shared across the agent_cli facade files.
const String menuDoneLabel = 'Done';

/// The status/placeholder label for a setting with nothing configured.
/// Internal: shared across the agent_cli facade files.
const String notConfiguredLabel = 'not configured';

/// The redaction settings section: the hub menu key, the YAML path root,
/// and the [applicationNote] section name.
/// Internal: shared across the agent_cli facade files.
const String redactSectionKey = 'redact';

/// The per-field YAML key of the redaction minimum-entropy setting
/// (menu pick key too).
/// Internal: shared across the agent_cli facade files (doc-only: the
/// facade barrel re-exports this library, and an @internal top-level name
/// trips invalid_export_of_internal_element there).
const String redactionKeyMinEntropy = 'minEntropy';

/// The per-field YAML key of the redaction minimum-length setting
/// (menu pick key too).
/// Internal: shared across the agent_cli facade files (doc-only: the
/// facade barrel re-exports this library, and an @internal top-level name
/// trips invalid_export_of_internal_element there).
const String redactionKeyMinLength = 'minLength';

/// The per-field YAML key of the redaction path allowlist setting
/// (menu pick key too).
/// Internal: shared across the agent_cli facade files (doc-only: the
/// facade barrel re-exports this library, and an @internal top-level name
/// trips invalid_export_of_internal_element there).
const String redactionKeyAllowlist = 'allowlist';

/// The per-field YAML key of the redaction tool-output allowlist setting
/// (menu pick key too).
/// Internal: shared across the agent_cli facade files (doc-only: the
/// facade barrel re-exports this library, and an @internal top-level name
/// trips invalid_export_of_internal_element there).
const String redactionKeyToolAllow = 'toolAllow';

/// The images settings section: the flow key, the YAML path root, and the
/// hub menu key.
/// Internal: shared across the agent_cli facade files.
const String imagesSectionKey = 'images';

/// The power settings section: the flow key, the YAML path root, and the
/// hub menu key.
/// Internal: shared across the agent_cli facade files.
const String powerSectionKey = 'power';

/// The MCP server kinds: the add-server pick key, the edit-menu field
/// label, and the config kind comparison.
/// Internal: shared across the agent_cli facade files.
const String mcpKindStdio = 'stdio';
const String mcpKindRemote = 'remote';

/// The TTSR rule actions: enable/disable and delete.
/// Internal: shared across the agent_cli facade files.
const String ttsrRuleActionToggle = 'toggle';
const String ttsrRuleActionDelete = 'delete';

/// The MCP server edit-menu delete action key.
/// Internal: shared across the agent_cli facade files.
const String mcpServerActionDelete = 'delete';

/// The toggle direction hint shown when the setting is currently off
/// (picking it turns it on).
/// Internal: shared across the agent_cli facade files (doc-only: the
/// facade barrel re-exports this library, and an @internal top-level name
/// trips invalid_export_of_internal_element there).
const String toggleDirectionOn = 'off → on';

/// The provider kind every fresh config ships as its default — the same
/// factory kind `startup.dart` pins its factory triple with. That twin is
/// library-private to startup.dart (a separate library), so this library
/// declares its own.
/// Internal: shared across the agent_cli facade files (doc-only: the
/// facade barrel re-exports this library, and an @internal top-level name
/// trips invalid_export_of_internal_element there).
const String factoryProviderKind = 'openai-completions';
