# CLI

The `fah` / `fa` CLI (`bin/fah.dart`). Related: [providers.md](providers.md) for the provider catalog, [project-layout.md](project-layout.md) for the broader codebase.

## Top-level

- `bin/fah.dart` — the `fah`/`fa` CLI. REPL (no args) or headless (`fa "prompt"`/`-p`, mutually exclusive). First positional naming an EXISTING file is the prompt source (`.md`/`.txt` inlined, others attached by reference; `-p` is verbatim). Args parsed in `lib/src/cli/cli_args.dart` (pure Dart). Headless: exit 0/1/130; `CliIO` contract — `write` = primary stream, `writeln` = diagnostics (stderr headless). Headless run lifecycle (`headless:` config, gh-1459): after the final answer the run drains live background jobs under `shellJobDrainMs` (30 min default; `0` = shell jobs detach at once) with `shellJobQuietMs` (5 min default; `0` = off) liveness steers. The wait contract is END-TURN (gh-2494): when only background jobs remain, the model does other work or ends its turn — the settle notice starts the reaction run, and the first drain round emits ONE model-visible notice (`Background shell-job drain active: N job(s) … ending your turn is correct; do not sleep or poll bash_job in a loop`, bounded ids/config facts only) alongside the host `⏳ waiting:` line; no-job and `shellJobDrainMs: 0` runs emit no such promise. Polling evidence (why the contract exists): run 46186528757 burned 81 minutes in 201 sleep cycles + 214 bash_job calls; the gh-2554 recurrence 499 requests / 472 shell — see `docs/bench.md` § Background-job waits. Compact on exit (gh-2507): after the drain, ONE floor-gated compaction pass (16 foldable messages / 4096 foldable transcript tokens — the newest real user turn, at exit the original assignment, never folds) folds the run's raw history into a checkpoint so the next resumed leg starts with minimal cold-start tokens — the persisted `… records hidden at run exit …` notice and the `compacted at exit` receipt carry the leg state; `headless: compactOnExit: false` is the A/B kill switch (skips log their reason). TUI leaves the mouse to the terminal by default (native select-to-copy); `FA_TUI_MOUSE=1` (`AgentCliConfig.tuiMouseCapture`) captures it for wheel scrolling.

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

## Voice2Voice live mode (`/voice`)

`/voice` toggles live voice mode on the active agent (`/voice on` / `/voice off`,
bare `/voice` switches it on when off and off when on, `/voice stop` is an
alias for off; any active agent/session can enter voice mode through the
shared SDK `VoiceAgentMode`). Voice mode injects the voice-agent system prompt
(`prompts/voice/agent_system.md`) plus the project's `VOICE.md` instructions
into `agent.state.systemPrompt` and restores the original prompt on stop;
`VOICE.md` is re-read before every voice turn, so the voice agent can persist
rules by writing to `VOICE.md` (project root or `~/.fah/VOICE.md`) and they
reach the next prompt immediately.

`/voice` starts a pure-Dart `fa_voice` live session over the active session:
macOS captures PCM through `ffmpeg`/`ffplay` (`lib/io.dart` edge); transcripts
steer the ONE active agent through `AgentCliSteering.steerResolved`, streamed
assistant text is chunked and spoken through the OpenRouter TTS wire, and
barge-in cancels playback. `/voice stop` (or `/voice` again) tears it down;
no audio backend or key prints an actionable message. The platform-free core
lives in `packages/fa_voice`; snapshots use a fake edge in tests.
