# CLI

The `fah` / `fa` CLI (`bin/fah.dart`). Related: [providers.md](providers.md) for the provider catalog, [project-layout.md](project-layout.md) for the broader codebase.

## Top-level

- `bin/fah.dart` — the `fah`/`fa` CLI. REPL (no args) or headless (`fa "prompt"`/`-p`, mutually exclusive). First positional naming an EXISTING file is the prompt source (`.md`/`.txt` inlined, others attached by reference; `-p` is verbatim). Args parsed in `lib/src/cli/cli_args.dart` (pure Dart). Headless: exit 0/1/130; `CliIO` contract — `write` = primary stream, `writeln` = diagnostics (stderr headless). TUI leaves the mouse to the terminal by default (native select-to-copy); `FA_TUI_MOUSE=1` (`AgentCliConfig.tuiMouseCapture`) captures it for wheel scrolling.
- Headless exit vs waiters (the timer/job asymmetry, gh-2496): after the final answer headless DRAINS live background shell jobs and in-flight subagents (shared ceiling `headless.shellJobDrainMs`, default 30 min), but ARMED `schedule_message` timers do NOT hold the run — the process exits and the message delivers on the NEXT run start (records persist and re-arm at boot). The detach summary on stderr says so (`N background jobs detached (logs: .fah/bash_jobs/) · M timers armed`). For an in-run wait, start a background shell job (`bash background:true` — it rides the drain) instead of a timer; `--wait-for-jobs` is the opt-in that stays alive for waiters incl. due timers (bounded by `waiting.waitCeilingMinutes`). Tool description: `scheduleMessageTool` (`lib/src/messaging/schedule_message_tool.dart`).

## REPL machinery

- `lib/src/cli/` — REPL machinery: `/provider [name] [baseUrl] [token] | custom` (guided wizard in `provider_flow.dart` + `provider_commands.dart`), `/provider copilot` (device flow or pasted token; fine-grained PATs ride PAT mode — no exchange), `/provider export` + `/provider import` (issue #2090: the CURRENT provider via a passphrase-encrypted clipboard container; `/provider export cicd [auth]` for CI/CD JSON or the bare secret value), custom providers in `customProviders:` section of `~/.fah/config.yaml`. `/models` also manages `models:` section: `/models config`/`set <slot> <model> [baseUrl]`/`remove <slot>` (persisted via `onModelsConfigChanged`), `/model <name>` resolves `models.custom`. Keys: env first, then secure store (`lib/src/secrets/secure_key_store*.dart` — Keychain/Secret Service/PasswordVault, IO backends only in `lib/io.dart`), preloaded into `SecureKeyCache`. DEFAULT endpoint resolves env → `FA_KEY_<HOST>` → `FA_KEY_<HOST>_<NAME>` → legacy; other endpoints resolve ONLY scoped store keys; `/key set` writes store-only. ALL TUI pickers have type-to-filter + backspace. Provider→model pick flows in `lib/src/cli/settings_flow.dart` NAMED `SettingsFlow` extension (public `runProviderModelFlow`/`startChatModelFlow`/`startMediaSlotFlow`/`startAgentModelFlow`). Model-list fetch dispatches per dialect (`_fetchProviderModelIds`):

| spec | endpoint | auth |
| --- | --- | --- |
| CodeMie (URL marker) | `/llm_models` | saved entry's own key |
| DIAL (`provider: 'dial'`) | `/openai/models` | `Api-Key` header |
| else | OpenAI `/models` | env / scoped store |

Failures fall back to manual entry. `startAgentModelFlow` pins the `smol`/`subagent` role chains through `ModelRolesResolver.setRoleChain`/`clearRoleChain` (the resolver is created on demand when the config had no `roles:` section — `AgentCliConfig.modelRolesResolver` is mutable) and persists via `onModelsConfigChanged` (`bin/fah.dart`'s `persistConfig` reads the live resolver config).

- `lib/src/prompts/prompt_overrides.dart` — `prompts:` config section maps prompt names to file path or inline text; strict validation; flags `--system-prompt(-file)` > config > built-in.
- `lib/src/cli/cli_help.dart` — full `fah --help` text, guarded by `test/cli/cli_help_test.dart` (update BOTH).
- `lib/src/web_search/` — `web_search` (DDG keyless → Brave/Tavily keyed) and `web_fetch` (HTML→markdown, pub.dev handler) via `builtinTools(env, webSearch:)`.
- `lib/src/model_roles/provider_catalog.dart` — provider table (incl. `chatgpt` Codex-backend `chatgpt-codex`); specs default `input: ['text','image']` (vision). `FA_PROVIDERS` dart-define / runtime env (`providerFilterEnvOverride`, wired from process env in `bin/fah.dart`; define wins) allowlists per build — `enabledProviders`/`providerEnabledInBuild`/`catalogProvider` honor it, default everything on (`test/build_filter/provider_filter_test.dart`).

## Interactive network account/device commands

In the TUI, `/network login` uses OAuth loopback; `/network login --jwt`
prompts for a masked pasted token when that is preferable. `/network enroll`
prompts for a friendly device name (blank keeps the hostname), or accepts
`--name <name>`. Use `/network rename <name>` or `/network rename --clear` to
change the enrolled label, and `/network status` / `/network devices
[--roster]` to inspect state. Successful enrollment points to the app Devices
surface: live sessions are steerable and catalog sleepers can be woken there.

The existing DAP wizard is unchanged: bare `/network` and `/network join
<invite>` still work. `/network dap …` is an explicit alias, and `/network
help` lists both the account/device commands and the DAP entry points. All
account/device commands reuse `NetworkCommandRunner`; only the TUI prompt and
notice adapters differ from headless `fa network`.

## Provider catalog (CLI auth flows)

See [providers.md](providers.md) for the full provider catalog with auth mechanisms, endpoint patterns, and CLI flags.

## `/settings` hub

Interactive TUI picker; line mode prints a summary. Entries launch the same flows the dedicated slash commands open:

| Entry | Slash command |
| --- | --- |
| Provider | `/provider` |
| Edit / delete provider | `/provider` edit / delete |
| Chat model | `/model` |
| Model parameters | `/settings model_params` |
| Media models | `/models` |
| Agent models | `/models` (agent roles) |
| Approval mode | `/approval` |
| Agent mode | `/agent` |
| API keys | `/key` |
| MCP servers | `/mcp` |

## JS extensions

Sandboxed `main.js`+`manifest.json` add-ons (issue #32) loaded into the
agent: tools with approval tiers, lifecycle hooks, slash commands, provider
flows — one quickjs-ng engine per extension, gated by manifest capabilities
granted at a TOFU trust prompt. Install sources: local dir/zip, `gh:owner/repo`,
`catalog:<id>`, `--bundled`. Headless: `fa ext list|install|remove|update|audit`
(`--pin`/`--trust` for CI); in-REPL: the `/ext` family. `.fah/bootstrap.yaml`
(project + user) auto-installs a pinned set at every start. Authoring guide,
full `jsr.ext.*` API reference, and the security model:
[js-extensions.md](../js-extensions.md).
