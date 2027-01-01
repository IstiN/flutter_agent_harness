/// The `fa --help` text: a complete, grouped reference of every invocation
/// shape, flag, provider, config section, and REPL command the CLI actually
/// supports. Plain grep-friendly text (like git help); kept in pure Dart so
/// tests can guard that it stays in sync with the flags `parseCliArgs`
/// accepts and the features the binary wires.
///
/// This is terminal output, not an LLM prompt — it deliberately does NOT
/// live under `prompts/` (see AGENTS.md).
library;

/// The full `--help` output printed by the `fa` executable. [version] is
/// threaded through from the executable (`_version` in `bin/fah.dart`) — the
/// single source of truth shared with `--version` — and rendered in the
/// header line.
String cliHelpText(String version) =>
    '''
fa — flutter_agent_harness CLI agent v$version${_buildFilterNote()}

USAGE
  fa [options]                          interactive REPL
  fa [options] "fix the tests"          headless: run one prompt and exit
  fa [options] -p "fix the tests"       headless, prompt used verbatim
  fa [options] --prompt-file p.md       headless, prompt read from a file
  fa [options] notes.md "summarize"     headless, existing file as prompt source

INVOCATION
  Interactive REPL: no prompt arguments. Type a message to run the agent;
  /commands manage the session (see REPL COMMANDS below). While a run is
  streaming, typed input steers the agent; Ctrl-C aborts the run, Ctrl-C
  while idle exits.

  Headless mode: a prompt via positional arguments (joined with spaces) or
  -p/--prompt runs a single non-interactive prompt and exits. The response
  streams to stdout; tool indicators and notices go to stderr (stdout stays
  pipeable). Nothing is ever prompted interactively — approval/ask prompts
  are denied per the non-interactive rule. The session persists like a
  normal REPL turn (including auto-compaction). Exit codes: 0 ok,
  1 provider error, 130 aborted (Ctrl-C).

  File-as-prompt: a first positional naming an EXISTING file is the prompt
  source — text files (.md, .markdown, .txt) are inlined as the prompt, any
  other file is attached as a path reference the agent can open with its
  tools; trailing text appends as the instruction. A path that does not
  exist is treated as plain prompt text. -p text is always used verbatim
  (never a file). --prompt-file is the explicit form: the file is read as
  UTF-8 and sent verbatim, whatever its extension; a missing or unreadable
  file is a usage error (exit 64).

OPTIONS
  -p, --prompt <text>          Run a single headless prompt and exit
  -f, --prompt-file <path>     Read the headless prompt from a file (UTF-8,
                               sent verbatim). Cannot be combined with
                               --prompt or positional arguments.
  --attach <path>              Attach a file to the headless prompt
                               (repeatable). Images (png/jpeg/gif/webp,
                               sniffed from the magic bytes) ride inline
                               as base64 blocks; anything else passes
                               through as a path reference the agent
                               opens with its tools. Requires a prompt.
  --output <mode>              Headless stdout mode: `events` streams the
                               HEP v1 JSONL protocol for supervisors
                               (docs/hep.md; `events=full` adds raw
                               tool-call arguments); `json` pairs with
                               --version. Default: the reply text.
  --output-format <format>     Headless output format: `text` (default) or
                               `stream-json` — one JSON agent event per
                               line on stdout (session header first,
                               agent_settled last; pi --mode json /
                               claude-code stream-json parity;
                               `--mode json` is an alias).
  --model <id>                 Model id (default per provider, see PROVIDERS)
  --provider <kind>            openai-completions | anthropic | google | dial
                               | minimax | zai
                               (default: openai-completions, via OpenRouter)
  --base-url <url>             Override the provider API base URL
  --mode <name>                Initial mode: code | architect | review
                               (`json` is the stream-json output alias)
  --system-prompt <text>       Override the system prompt for this run
                               (verbatim; beats the config prompts: section
                               and the built-in mode prompts)
  --system-prompt-file <path>  Same, but read from a Markdown file
                               (frontmatter stripped; ~ expanded; relative to
                               the current directory). Cannot be combined
                               with --system-prompt.
  --vision-model <id>          Enable the inspect_image tool with this vision
                               model (e.g. gpt-4o, openai/gpt-4o)
  --vision-base-url <url>      Override the vision provider base URL
  --transcribe-model <id>      Enable the transcribe_audio tool with this
                               transcription model (default: whisper-1)
  --transcribe-base-url <url>  Override the transcription endpoint base URL
  --plugin <name>              Enable a built-in plugin (repeatable):
                               inspect_image, transcribe_audio
  --prompt-template-dir <path> Add a prompt template directory (repeatable)
  --cwd <dir>                  Working directory (default: current directory)
  --session-root <dir>         Session storage root (default: ~/.fah/sessions;
                               macOS: ~/Library/Group Containers/group.dev.fa1.shared/fa/sessions)
  --session <name>             Resume or create a named session for this cwd
  --resume, --r                Start the newest session of this folder
                               (interactive TUI; headless when a prompt
                               is given)
  FAH_JOB_LOG_DIR=<dir>        Relocate the background-job logs (default
                               <cwd>/.fah/bash_jobs); bench/unattended runs
                               point it outside the task workspace. Job logs
                               are secret-redacted at rest.
  --cube <name>                Apply a cube sandbox profile by name
                               (.fah/cubes/<name>.yaml); wins over the
                               config cube: section
  --cube-config <path>         Apply a cube from an explicit manifest path
                               (~ expanded)
  --tools <id>=on|off,...      Capability-gated tool availability for this
                               run (csv: web_search=off,mcp:fs=on); wins
                               over the FA_TOOLS env var and the config
                               tools: section
  --global                     Save session config edits to the global
                               ~/.fah/config.yaml even for sections the
                               project .fah/config.yaml carries (memory/
                               cube/spills/compaction/trajectory/
                               logging are written THERE by default — the
                               scope that wins at boot; tools: always
                               lands global). Use when the workspace's
                               .fah/config.yaml is not this machine's to
                               edit
  --pi                          pi benchmark mode (issue #679): 4-tool
                               surface (read/write/edit/bash), bare
                               prompt; wins over FA_PI_MODE=1 and the
                               config agent.mode setting
  --debug-secrets               Log every secure-store key read at boot
                               (found / absent / error: diagnostic) and
                               warn when config-referenced keys resolve
                               nothing — diagnose a keyless-after-launch
                               boot. Same effect as FA_DEBUG_KEYS=1
  --log-level <level>           Console log dial (issue #2117):
                               off|error|warn|info|debug|trace. Filters
                               the INTERACTIVE console (default warn)
                               and fa.log independently; precedence
                               flag > FA_LOG_LEVEL env > project
                               .fah/config.yaml logging: > user
                               ~/.fah/config.yaml logging: > default.
                               /log <level> switches the console live.
                               Headless stdout is never filtered unless
                               this flag or the env is passed (the
                               pinned HEP/stream-json contract)
  --no-format                   Render assistant markdown raw, even on a
                               color TTY (issue #774). Same effect as
                               the FA_NO_FORMAT env var; piped or
                               redirected output is always raw
  --stream-thinking             Stream the model's thinking deltas live,
                               dimmed, in line mode and headless runs
                               (gh-1198) — the TUI always streams them.
                               Wins over the output.streamThinking
                               config for the run; without it, a
                               reasoning phase with no events prints a
                               periodic `… reasoning Ns` liveness line
  --no-stream-thinking          Silence the thinking deltas for this run
                               (gh-1433): headless runs stream them by
                               default (the log is the UI); this flag
                               restores the legacy quiet and the
                               reasoning liveness line instead
  --log-file <path>            Tee every printed line (assistant text,
                               tool trace, diagnostics) to <path> as it
                               is produced — a live, `tail -f`-able
                               session trace even when a parent CLI
                               captures stdout; truncated on start; the
                               FA_LOG_FILE env var is the default when
                               the flag is absent
  --compact-on-exit            Force the end-of-run compaction pass on
                               even for unnamed one-shot print runs
                               (gh-2892); wins over FA_COMPACT_ON_EXIT
                               and headless.compactOnExit
  --no-compact-on-exit         Skip the end-of-run compaction pass for
                               this run (gh-2892): stateless callers
                               (pr_review legs, filters, one-off
                               scripts) exit right after the reply
                               instead of paying a 2-3m summarization
                               stall; wins over FA_COMPACT_ON_EXIT and
                               headless.compactOnExit. Resumable
                               `--session` runs keep compacting unless
                               below the window-ratio floor
                               (headless.compactOnExitMinWindowRatio,
                               default 0.20) or far from any learned
                               message cap; the pass itself is bounded
                               by headless.compactOnExitTimeoutSeconds
                               (default 45s). FA_COMPACT_ON_EXIT
                               (0/false/off | 1/true/on) is the env
                               default when the flag is absent
  --help, -h                   Show this help
  --version                    Print the version

QUICK COMMANDS
  update                       Download the latest release binary and swap
                               it in (pub-global installs re-activate);
                               `auto_update: notify|true|false` gates the
                               boot check, /update runs it in-session
  network                      fa network login [--jwt <token>], logout,
                               enroll, status, devices [--roster],
                               rename <name>. Browser OAuth uses a
                               loopback callback;
                               --jwt is the one-step headless path. Account
                               and device credentials live under
                               ~/.fah/network/ and are never printed.
  dap                          fa dap start [--port N]: the one-step local
                               DAP hub — probes the port (foreign server =
                               clear error), spawns `fa hub serve`
                               detached, asks for the master key ONLY when
                               a protected hub is being created or joined
                               (hidden input; enroll retries 3x then
                               points at manual recovery), and persists
                               the hub-issued client secret (0600) so the
                               next fa boot is online by itself — hub
                               peers appear in agent_directory. An already
                               running hub attaches with no prompts.
                               fa dap stop: graceful stop naming connected
                               peers (e.g. Browser); works from any CLI
                               instance, exactly once (pid state in
                               ~/.dap/hub.pid). fa dap status: running/
                               stopped, url, pid, peers. The hub layer in
                               the messaging fabric has a kill switch:
                               fabric.hub: false in ~/.fah/config.yaml
                               restores the legacy file-only behavior.
  uninstall                    Remove the binary and its PATH entry after a
                               y/N confirmation; ~/.fah (sessions, config)
                               is kept unless a second confirmation says yes
  trajectory                   fa trajectory <view|tail|cost|inspect|
                               export> [sessionId] [--json] [--at N]
                               [--format atif] [--output path]: read-only
                               views over a stored session's trajectory
                               ledger — view renders the rows (--at N
                               pins the snapshot to record N), cost the
                               per-request token/cost table, tail
                               follows the live session, inspect <n>
                               prints full detail for one record; --json
                               emits one JSON object per row. export
                               writes the whole snapshot as an ATIF
                               document (gh-1681: harbor/leaderboard
                               trajectory.json) to --output (or stdout).
                               An unknown session or out-of-range record
                               exits 1 with a message on stderr.
  session                      fa session list [--json] [--flat]
                               [--archived]: the tree-grouped session
                               listing (agents nested under parents);
                               --archived lists only the archived ones.
                               fa session archive|unarchive <name|id>:
                               archive (hide from every list) or restore
                               a session — one session_archived record,
                               the transcript stays put. fa session repair
                               <sessionId|path> [--dry-run]: rewrite a
                               bloated session file dropping the
                               append-only custom ledgers
                               (model_request_summary, registry
                               snapshots) so a marathon session resumes
                               instead of exhausting the heap; the
                               conversation is kept verbatim and the
                               original preserved as <file>.bak. fa
                               session slim <sessionId|path>
                               [--dry-run]: externalize a legacy
                               ledger's inline base64 image payloads
                               into the image registry beside the file
                               (issue #2509 — ≥80% off a photo-heavy
                               ledger); ids and tree untouched, the
                               original preserved as <file>.bak. A live
                               session (fresh heartbeat) is refused.
  import                       fa import --harness=<omp|kimi|opencode|
                               claude> (--all | --session=<id|prefix>)
                               [--session-root=<path>] [--cwd=<path>]:
                               import another harness's per-project
                               session history (omp and claude today;
                               kimi/opencode pending their format
                               spikes) into fa's own store as new,
                               standalone sessions — discoverable in fa
                               session list, fa trajectory view and the
                               /sessions picker, resumable like any fa
                               session. Discovery is scoped to the
                               current folder; foreign stores are
                               read-only; re-imports of an already
                               imported session are skipped. Exit 0 ok,
                               1 usage, 2 store missing, 3 nothing
                               imported.
  config                       fa config export-providers [--out
                               <file.fahx>] [--passphrase-stdin]: write
                               the saved custom providers (plus their
                               keys, resolved from the environment /
                               secure store) to a passphrase-encrypted
                               .fahx file — the fallback sync tier when
                               browser pairing is unavailable; import
                               lands with the extension half
  provider                     fa provider export <name> [--check]:
                               print the shell export lines
                               (OPENAI_API_KEY + OPENAI_BASE_URL) for
                               the saved ChatGPT/Codex login <name> —
                               the access token is refreshed when
                               stale; the refresh token never prints.
                               --check reports credential health
                               without any secret

  ext                          fa ext <list|install|remove|update|audit|
                               enable|disable> [--json]: manage JS
                               extensions headless. list shows engine
                               availability, scope/kind/version and trust
                               state (platform-incompatible entries are
                               marked "unsupported here"). install sources:
                               ./path | /abs | path.zip | gh:owner/repo |
                               https://github.com/owner/repo | catalog:<id>
                               | <id> | --bundled [name] (bare --bundled =
                               all bundled); flags --pin <sha256>, --trust,
                               --strict. Interactive installs review a
                               trust prompt; non-interactive installs
                               REQUIRE --trust --pin. update re-plans from
                               the recorded trust source (hash-only changes
                               auto-apply headless; capability changes need
                               an interactive re-approval). audit prints the
                               trust record. enable/disable are REPL-only
                               (/ext inside fa). Every normal start applies
                               .fa/bootstrap.yaml (project, then user)
                               idempotently — entries: source [+ pin]; E15
                               failures are named on stderr; E16 name
                               conflicts: project wins. FA_EXT_BOOTSTRAP_
                               STRICT=1 makes bootstrap failures fatal.
  jsr                          fa jsr widget:test <path> [--event ID]...
                               [--expect-state JSON] [--seed-storage JSON]
                               [--json] | fa jsr widget:screenshot <path>
                               [--out png] [--width N] [--height N]
                               [--theme name] [--scale S] [--freeze-clock]:
                               pass-through to the js_widget_runtime
                               package's own agent CLI (bin/jsr_widget.dart,
                               jsr >= 0.4.128) — run real widget tests and
                               render PNG screenshots from any consumer
                               project. The package resolves from THIS
                               project's .dart_tool/package_config.json and
                               flutter must be on PATH (missing either =
                               a named one-line error); stdout/stderr pass
                               through verbatim and the exit code propagates
                               (CI-usable). /jsr … is the REPL alias.
                               Unknown flags are forwarded untouched — the
                               flag surface is owned by the jsr CLI.

PROVIDERS AND API KEYS${_providerSectionSuffix()}
  openai-completions (default)
      Key: OPENROUTER_API_KEY (fallback OPENAI_API_KEY)
      Default model: anthropic/claude-sonnet-4 @ https://openrouter.ai/api/v1
  anthropic
      Key: ANTHROPIC_API_KEY
      Default model: claude-sonnet-4-5 @ https://api.anthropic.com
  google
      Key: GOOGLE_API_KEY
      Default model: gemini-2.5-pro @
      https://generativelanguage.googleapis.com/v1beta
  dial
      Key: DIAL_API_KEY (sent as the Api-Key header, not Bearer)
      EPAM DIAL Core: chat at {baseUrl}/openai/deployments/<model>/chat/
      completions; --model names the deployment (required, no default).
      Default endpoint https://ai-proxy.lab.epam.com; override with
      --base-url. DIAL_API_VERSION optionally appends ?api-version=<value>.
  zai
      Key: ZAI_API_KEY (fallback Z_AI_API_KEY)
      Default model: glm-5.3 @ https://api.z.ai/api/coding/paas/v4
      (the CODING plan endpoint; an env key activates it out of the box
      when no provider is configured).

  Custom endpoints: --provider openai-completions --base-url <url> talks to
  any OpenAI-compatible server — a local Ollama (http://localhost:11434/v1),
  Ollama Cloud (https://ollama.com/v1), vLLM, etc. Pick the model with
  --model. The API key is optional there: local servers (llama.cpp, Ollama,
  LM Studio) need none, and no Authorization header is sent without one.

  Env preconfig (Docker/headless): FA_PROVIDER_TYPE + FA_PROVIDER_CONFIG
  boot a declared provider with no saved config, and the declaration is
  the session default for every model role (default/smol/slow/plan) —
  the same selection a /provider switch makes:
      FA_PROVIDER_TYPE=zai
      FA_PROVIDER_CONFIG='{"baseUrl":"https://api.z.ai/api/coding/paas/v4",
        "model":"glm-5.3","apiKeyEnvVar":"ZAI_API_KEY"}'
      ZAI_API_KEY=sk-...
  baseUrl and model are required (no catalog defaults — a missing field
  fails at boot). apiKeyEnvVar is optional: declared, the named var (or
  its _BASE64 twin) must hold the key; omitted, the provider boots
  keyless and the spec's usual env names are never probed. thinkingLevel
  is optional (minimal|low|medium|high|xhigh|max; xhigh/max fold to high)
  and requests reasoning from adapters that support it. Every text
  value has a base64 twin (FA_PROVIDER_CONFIG_BASE64,
  <apiKeyEnvVar>_BASE64) for platforms that mangle special characters:
  the plain value wins when both carry the same value; mismatched or
  malformed twins fail loud at boot. wire is optional and declares the
  adapter kind the endpoint speaks (openai-completions, anthropic, …);
  it engages only when it differs from the provider record's own kind.
  A vendor-prefixed model (zai/glm-…) whose prefix names another dialect
  boots with a warning on routers and unknown/private endpoints
  (translating proxies — bifrost, LiteLLM — route vendor/ prefixes as
  keys); only the family-exclusive vendor endpoints (api.anthropic.com,
  …) still fail fast on a mismatch.

  In the REPL, /provider [name] [baseUrl] [token] switches the provider and
  endpoint live (openrouter, kimi, openai, anthropic, google, codemie, dial,
  minimax, zai, or a saved custom provider by name): without a token the key
  resolves per below; an explicit
  token is persisted in the OS secure store when one is available — under an
  endpoint-scoped name (FA_KEY_<HOST>, the same scheme custom providers
  use), never the shared env name, so a key written for one endpoint cannot
  be picked up by another. /provider custom starts a guided setup: pick the
  api type from a menu (openai-like / anthropic-like / google-like), enter
  the base URL (Enter applies the shown default), optionally a key, then the
  model — from the endpoint's /models list when it has one, typed manually
  otherwise. The provider is saved (customProviders: in ~/.fah/config.yaml)
  and listed first in the /provider picker, remembering its last-used
  model; selecting a saved provider in /provider opens its Edit/Delete
  picker.
  /provider openrouter oauth opens a browser PKCE flow that mints a user-
  controlled OpenRouter API key and stores it as OPENROUTER_API_KEY; add
  `headless` for terminals without a browser (copy the URL, paste the code).

  Secure key storage: keys resolve in order — a genuine environment value
  of the catalog env names, then the endpoint-scoped secure-store entry
  (FA_KEY_<HOST>, or FA_KEY_<HOST>_<NAME> for a saved custom provider —
  several accounts on the same endpoint keep separate keys), then legacy
  env-name store entries written by older versions. The store is the macOS
  Keychain, Secret Service on Linux (secret-tool/libsecret; unavailable on
  headless hosts), or the Windows Credential Locker. /key shows per key
  where the value comes from (never the values), /key set <NAME> <value>
  stores, /key delete <NAME> removes. Rotation stacks (NAME_2, ...) stay
  env-only.

  Vision: VISION_API_KEY for --vision-model (defaults to the main key).
  Transcription: TRANSCRIBE_API_KEY for --transcribe-model (defaults to the
  main key).
  Web search: AIIN_API_KEY (the same sk-aiin-style user key used for AIIN LLM
  calls) adds Perplexity (AIIN) first in the auto chain;
  PERPLEXITY_SEARCH_URL overrides its proxy endpoint. Keyless DuckDuckGo
  works out of the box; BRAVE_API_KEY and TAVILY_API_KEY add those providers
  as fallbacks.
  Key rotation: stack numbered suffixes on any key (OPENROUTER_API_KEY_2,
  OPENROUTER_API_KEY_3, ...) — the model-roles resolver rotates them on
  rate limits.

MODEL ROLES (~/.fah/config.yaml)
  The optional roles: section pins intent-based roles (default, smol, slow,
  plan) to ordered fallback chains. On 429/quota the run rotates stacked
  keys for free, retries the entry with backoff, then fails over to the next
  chain entry — every step announced, never silent. The smol role backs
  compaction summaries; modelOverrides: scopes chains to path prefixes;
  retry: tunes the backoff policy. Example:

    roles:
      default:
        - openrouter/anthropic/claude-sonnet-4
        - provider: openai
          model: gpt-4o
          apiKeyName: OPENAI_API_KEY   # optional; also baseUrl,
                                       # contextWindow, maxTokens
          thinkingLevel: high          # optional: minimal|low|medium|high|
                                       # xhigh|max (xhigh/max fold to high)
      smol:
        - openrouter/openai/gpt-4o-mini
    modelOverrides:
      - path: ~/work/acme
        roles:
          plan:
            - anthropic/claude-opus-4-5
    retry:
      retriesPerEntry: 2               # + baseDelayMs, maxBackoffMs,
                                       #   maxWaitMs, keyBackoffMs,
                                       #   maxWaitForLastEntryMs

  With no roles: section the CLI runs the single --provider/--model pair.
  /model lists the resolved roles and chains.

MODELS CONFIG (~/.fah/config.yaml)
  The optional models: section carries per-slot media model overrides (the
  same slot schema the Flutter app uses — a slot without an override falls
  back to the main connection) and named custom model definitions:

    models:
      slots:                       # imageGeneration, audioTts,
                                   # musicGeneration, videoGeneration,
                                   # vision, transcription
        vision:
          providerKind: openai-completions
          baseUrl: https://api.openai.com/v1
          modelId: gpt-4o
          apiKeyName: OPENAI_API_KEY   # optional; key NAME, never the value
      custom:                      # /model <name> switch targets
        fast:
          provider: openai             # catalog provider name
          baseUrl: https://api.openai.com/v1
          model: gpt-4o-mini
          contextWindow: 128000        # optional; also maxTokens, input

  In the REPL, /models config shows the effective configuration,
  /models set <slot> <model> [baseUrl] pins a media slot (the base URL
  defaults to the main connection's endpoint), /models remove <slot>
  returns a slot to the main connection — both persisted into the models:
  section. /model <custom-name> switches provider, endpoint, and model in
  one step using a models.custom definition.

PROMPTS
  Modes: the system prompt comes from the active mode — code (default),
  architect, review. Select with --mode or switch live with /mode, /code,
  /architect, /review.

  Prompt templates: Markdown files in .fah/prompts/, ~/.fah/prompts/, and
  every --prompt-template-dir become /name commands; /name args expand \$1,
  \$@, \$ARGUMENTS, \${1:-default}, \${@:2} in the template body.

  Prompt overrides: the prompts: section of ~/.fah/config.yaml replaces
  built-in prompts by name. A value is a FILE when it starts with /, ~/,
  ./, ../ or ends in .md/.markdown/.txt (~ expands, relative paths resolve
  against --cwd, frontmatter stripped, missing files are a hard error);
  anything else is inline text. Names:

    system                    alias for cli/mode_code
    cli/mode_code             base CLI system prompt (default mode)
    cli/mode_architect        architect mode system prompt
    cli/mode_review           review mode system prompt
    compaction/summary_system system prompt of the summarization call
    compaction/summary        first-summary instructions
    compaction/summary_update summary-update instructions
    compaction/turn_prefix    split-turn prefix instructions
    compaction/hide_judge     structured-engine hide-judge system prompt
    compaction/structured_checkpoint structured checkpoint instructions
    compaction/hand_over     merged hand-over instruction (gh-2394)
    compaction/pinned_operative pinned skill operative lines verbatim-preserve
                               duty (gh-1409)

  Example:

    prompts:
      system: ~/prompts/my_system.md
      cli/mode_review: "You are a terse reviewer."
      compaction/summary: ./prompts/summary.md

  Resolution order: --system-prompt[-file] flag > config prompts: override
  > built-in prompt. Mode prompts may use {{cwd}} (substituted with the
  working directory) — overrides too.

APPROVALS
  Tool calls are gated by capability tier (read < write < exec). Modes:
    always-ask   prompt for every write/exec call
    write        auto-approve read+write, prompt for exec
    yolo         auto-approve everything (default) — except critical bash
                 patterns (e.g. rm -rf /, force pushes), which still prompt
    autopilot    auto-approve everything, critical patterns included — never
                 asks; for runs without a user present (overnight/automation);
                 the old `unattended` spelling is still accepted
  /approval [mode] shows or sets the mode (persisted); /allow <tool>
  always-allows one tool (persisted). Prompt answers: y = once, n = deny,
  a = always for that tool. Non-interactive runs (headless or piped stdin)
  cannot prompt: prompt-policy calls are denied with a reason.

SESSIONS AND COMPACTION
  Every run (REPL or headless) appends to a JSONL session under the session
  root (--session-root, default ~/.fah/sessions; macOS: ~/Library/Group
  Containers/group.dev.fa1.shared/fa/sessions), laid out per working
  directory. Start with --session <name> or use /session, /session-new,
  /rename-session, and /sessions to manage named sessions. /reset starts a
  fresh session; /stats shows token/cost totals.

  When the context nears the model's window the history is auto-compacted:
  older messages are summarized (via the smol role when configured) and
  replaced by the summary; /compact does it on demand. Each fold prints a
  one-line marker (the full records/summary block needs
  tui.showCompactionDetails: true — the summary itself stays in the
  session file, reachable via compact_expand). Compaction prompts
  are overridable (see PROMPTS).

  Compaction engine (issue #148, default flip #287): compaction.engine =
  structured (default — hide → checkpoint + expand; markers like
  [3:hidden·tool_result·4.2k] replace hidden content and compact_expand
  restores it by id). Tier 2 (issue #1379): compact_expand also takes
  action=hide|pin|unpin — the agent can fold a dead segment into its
  marker on demand and shield segments from every hide/compact path.
  Engines: structured (above) or classic (legacy 1.0 — lossy prefix summary, the
  supported rollback). Scope: --compaction-engine flag > project
  .fah/config.yaml compaction: > ~/.fah/config.yaml compaction:.

  The checkpoint and rewind tools let the agent mark the session before an
  exploratory detour and later prune the transcript back to the mark,
  keeping a report of what it learned.

  TTSR stream rules abort a streaming run on regex matches in the model
  output, inject the rule body as a hidden reminder, and retry. Rules come
  from the ttsr: section of ~/.fah/config.yaml and from .fah/rules.yaml in
  the project (project rules win name clashes):

    ttsr:
      enabled: true                    # contextMode, repeatMode, repeatGap,
                                       # maxInjectionsPerTurn, retryDelayMs
      rules:
        - name: no-console-log
          pattern: "console\\\\.log\\\\("
          body: Do not use console.log; use the project logger.

TOOLS
  read             read files (line ranges, hashline tags, zip/tar members,
                   SQLite db:table targets)
  write            write whole files
  edit             exact-match edits or hashline patches
  ls               list directories
  bash             run shell commands (exec tier; critical patterns prompt)
  web_search       search the web (Perplexity/Brave/Tavily keyed; DuckDuckGo
                   keyless)
  web_fetch        fetch a page rendered as Markdown
  lsp              diagnostics/definition/references/rename via language
                   servers (project server map: .fah/lsp.json)
  task             spawn subagents — parallel batches, or background jobs
                   (background: true) whose results re-enter the conversation
                   as async-result messages; monitor with /tasks
  ask              ask the user structured questions mid-run
  checkpoint       mark the session for a later rewind
  rewind           prune the transcript back to a checkpoint
  inspect_image    analyze images (via --vision-model or the plugin)
  transcribe_audio transcribe audio (via --transcribe-model or the plugin)

PLUGINS
  --plugin <name> enables a built-in plugin (repeatable): inspect_image,
  transcribe_audio. The project file .fah/packages.yaml enables and
  configures plugins per project (same built-in names).

REPL COMMANDS
  /exit              quit
  /reset             start a new session
  /compact           summarize history to free context
  /theme [name]      hot-swap the TUI palette (site, catppuccin, nord,
                     dracula, or ~/.fah/themes/<name>.yaml); persists the
                     choice; bare /theme lists what is available
  /stats             show token and cost totals
  /tasks [cancel <id>] list (or cancel) background agents and shell jobs
  /trajectory [view|cost|tail|inspect <n>]
                     read-only views over the active session's trajectory
                     ledger (same verbs as `fa trajectory`)
  /jsr [widget:test|widget:screenshot] <path> [flags...]
                     jsr widget pass-through (same delegate as `fa jsr`):
                     run jsr widget tests / screenshots from the REPL
  /skills            skills menu (TUI): pick a skill to prefill /skill:<name>
                     in the input, manage third-party access, or import; in
                     line mode lists skills. /skill:<name> [args] invokes one
                     (a bare /<name> works too); /skills reload re-scans,
                     /skills access [ask|granted|denied] manages third-party
                     consent, /skills import copies third-party skills into
                     .fah/skills
  /theme [name|reset] switch the TUI color palette (bare: picker with
                      swatches in the TUI, table in line mode); the choice
                      persists as tui.theme; user themes load from
                      ~/.fah/themes/*.json
  /agents             list available agent types (built-in + discovered from
                      .fah/.agents/.claude/.github/.codex agents dirs)
  /cube [use <name|path>|off|reload|list|cache status|cache clear]
                     show or switch the cube sandbox profile (fa_cube;
                     manifests in .fah/cubes/<name>.yaml) and manage its
                     cache

SKILLS AND CONTEXT FILES
  Skills are SKILL.md files with YAML frontmatter (name, description),
  discovered from .fah/skills and .agents/skills under the project and the
  home directory (project wins name clashes). Claude Code (.claude/skills,
  .claude/commands), GitHub Copilot (.github/skills) and OpenAI Codex
  (.codex/skills) skills — plus their agent types (.claude/agents,
  .github/agents/*.agent.md, .codex/agents) — are picked up BY DEFAULT
  (opt-out: /skills access denied, or the skills: section in
  ~/.fah/config.yaml; `ask` restores the startup prompt). The / menu,
  /skills and /help list skills alongside commands —
  picking one fills the input with /skill:<name> ready for args. Invocation
  renders \$ARGUMENTS/\$N/\${CLAUDE_*}
  substitutions and !`cmd` shell injections, honors allowed-tools as
  per-turn approval grants, and context: fork runs the skill as a subagent.
  Only metadata enters the system prompt — the agent loads the body with
  the read tool when the task matches (progressive disclosure). AGENTS.md,
  CLAUDE.md, GEMINI.md, GOAL.md and DESIGN.md found from the working
  directory up to the git root (plus ~/.fah/AGENTS.md and GitHub Copilot
  instruction files) are merged into the system prompt, closest last, with
  a 32 KiB leaf-first budget.
  /model [id|?|N]    show model/roles, pick from known models, or switch
                     (a models.custom definition name switches provider,
                     endpoint, and model in one step)
  /models [filter]   list known models for the current provider;
  /models config     show the effective models: configuration (media slot
                     overrides + custom model definitions)
  /models set <slot> <model> [baseUrl]
                     pin a media slot to a model (persisted); the base URL
                     defaults to the main connection's endpoint
  /models remove <slot>
                     drop a media slot override (persisted; the slot falls
                     back to the main connection)
  /model-edit [contextWindow|maxTokens <n>]
                     show or override the active model's token limits for
                     this session (an endpoint-reported window from /models
                     wins over the 200k catalog default; persist per chain
                     via roles yaml contextWindow:/maxTokens:). Bare in the
                     TUI opens the Model capabilities flow pre-focused on
                     this model — the one editing surface (issue #1515)
  /provider [name] [baseUrl] [token] | custom | aiin [--no-browser] [key [apiKey]]
                     | openrouter oauth [headless] [--no-browser]
                     | chatgpt oauth [headless] [--no-browser] | /provider copilot
                     | /provider export
                     | codemie sso [orgUrl] [--no-browser] | dial setup | kimi
                     show or switch the provider/endpoint (token optional,
                     saved to the OS secure store when available); custom is
                     a guided setup that saves the provider (api type, url,
                     key, model); aiin signs in to aiin.by — the browser
                     flow registers a sk-aiin API key automatically
                     (a pasted key works too: /provider aiin key);
                     openrouter oauth authenticates via OpenRouter
                     PKCE and stores the resulting key in the secure store;
                     kimi switches to the Kimi Code OpenAI-compatible
                     endpoint (api.kimi.com/coding/v1, key: KIMI_API_KEY);
                     chatgpt oauth offers the saved ChatGPT accounts first
                     (pick one, or add another); a new sign-in stores the
                     OAuth credentials blob in that account's own
                     secure-store slot — access tokens refresh
                     automatically and the rotated blob is re-persisted;
                     chatgpt import [path] adopts an existing `codex
                     login` session (~/.codex/auth.json by default) into
                     the same slot — no browser round-trip (issue #1704);
                     codemie sso [orgUrl] signs in to a CodeMie organization
                     via browser SSO (localhost callback) and saves it as a
                     custom provider — the session JWT rides the standard
                     OpenAI-compatible adapter; dial setup runs the guided
                     DIAL Core flow (base URL, Api key, deployment) and
                     saves the org as a dial custom provider;
                     --no-browser skips the automatic browser launch —
                     the full authorization URL always prints (also on
                     timeout), and FA_NO_BROWSER=1 or a headless/SSH
                     session skips the launch automatically
                    /provider copilot connects a GitHub Copilot account via
                    the GitHub device flow (open the shown URL, enter the
                    code; also works headless) or by pasting an existing
                    GitHub token; a pasted fine-grained PAT (github_pat_…)
                    rides PAT mode — fa uses it directly against the
                    Copilot API, no token exchange; the account saves as a
                    named entry
                    (copilot-<login>, individual/business/enterprise/custom
                    endpoint) with its token in the secure store under
                    FA_KEY_COPILOT_<NAME> (env FA_COPILOT_CLIENT_ID
                    overrides the device-flow client id); the short-lived
                    Copilot token refreshes automatically
                    /provider export cicd [auth] exports the CURRENT
                    provider for CI/CD — the full JSON (config + embedded
                    secret) or, with auth, the bare secret value for the
                    secrets store; /provider export + /provider import move
                    the current provider between machines via a
                    passphrase-encrypted clipboard container
  /providers         provider queue editor (list/add/remove/move/test)
  /key [set|delete]  manage API keys in the OS secure store
  /mode [name]       show or switch the active mode
  /session [name]    show current or switch/create a named session
  /session-new <n>   create a new named session
  /sessions          list all sessions across workspaces
  /resume            switch to the most recent session
  /rename-session <n> rename the current session
  /archive-session [n]
                     archive a session (default: the active one; it
                     leaves the session lists, restorable later)
  /unarchive-session <n>
                     restore an archived session
  /archived-sessions list archived sessions
  /approval [mode]   show or set tool approval (always-ask|write|yolo|autopilot)
  /settings          settings hub: provider, model, approval, mode, cube
                     sandbox, keys, MCP (interactive picker in the TUI,
                     summary in line mode)
  /allow [tool]      always-allow a tool (or list them)
  /mcp [list|reload] show MCP servers or reload the config
  /tools [enable|disable <id> [global|project|session]|reload]
                     tool availability: list every known tool id with its
                     approval tier, on/off state, deciding scope, and the
                     reason when off; toggle a tool per scope (global
                     ~/.fah/config.yaml, project .fah/config.yaml, session
                     tools.yaml; deepest scope wins, capability is the
                     floor). Disabled tools are hidden from the model and
                     tombstoned at execution; /tools reload re-reads the
                     config files
  /dap [start|stop|  DAP hub menu — Start DAP locally (one step) / Stop DAP
  host ...]         by hub state, connection status, or connect to a hub
                     (agent-to-agent messaging; guide: docs/dap.md)
  /code              switch to coding mode
  /architect         switch to architect mode
  /review            switch to review mode
  /terminal-setup    Shift+Enter newline support per terminal (Ctrl+O
                     always inserts one; /help TERMINAL has the keys)
  /help [filter]     in-REPL command summary (/help hotkeys: key table)
  !<command>         run a shell command directly
  /<template> args   expand a prompt template (see PROMPTS)
  While a run is streaming, typed input steers the agent; Ctrl-C aborts.

TERMINAL
  The TUI captures the mouse so two-finger scroll scrolls the session
  (the alternate screen has no native scrollback). Select-to-copy still
  works through your terminal's bypass modifier — hold Shift and drag
  in most terminals. FA_TUI_MOUSE=0 hands the mouse back to the
  terminal for always-on native selection instead. Frames repaint
  differentially (only changed cells; a scroll is one scroll op) and are
  wrapped in DEC 2026 synchronized output when the terminal supports it —
  FA_TUI_SYNC=1/0 forces it on/off.
  While a run streams, Enter queues the message (❯ rows above the input);
  ↑ pops the last queued message back for editing. With an empty input
  ↑/↓ browses the submitted-message history (shell-style); PgUp/PgDn
  scrolls the transcript.
  Multi-line input: Shift+Enter inserts a newline on terminals that send
  it distinctly (kitty protocol, xterm modifyOtherKeys, macOS; Warp sends
  ESC+CR). In any terminal Ctrl+O (often Alt+Enter) inserts a newline;
  /terminal-setup prints the setup for yours.

CONFIGURATION FILES
  ~/.fah/config.yaml   user preferences: provider, model, baseUrl, mode,
                       approvalMode, allowedTools, plus the prompts:, roles:,
                       modelOverrides:, retry:, ttsr:, models:, cube:,
                       output:, logging:, and tools: sections. Invalid
                       roles/ttsr/prompts/models/cube/tools/logging
                       sections fail loudly at startup.
  .fah/config.yaml     project overrides: memory:, cube:, spills:,
                       compaction:, and logging: (console/file log dial,
                       issue #2117) travel with the repo; the project
                       section wins over the user one
  .fah/cubes/          cube sandbox manifests (--cube <name> and /cube use
                       resolve <name>.yaml here); the project .fah/
                       config.yaml cube: section picks the startup default
  .fah/packages.yaml   project plugin configuration
  .fah/rules.yaml      project TTSR stream rules
  .fah/lsp.json        project LSP server map
  .fah/prompts/        project prompt templates (~/.fah/prompts/ for user)
  ~/.dap/              DAP hub state: identity keys, channels.json,
                       config.json (see docs/dap.md)
  ~/.fah/sessions/     session storage root (Linux/Windows)
  ~/Library/Group Containers/group.dev.fa1.shared/fa/sessions/  session storage root (macOS)
''';

/// The build-time provider filter note (empty without `FA_PROVIDERS`).
String _buildFilterNote() {
  const define = String.fromEnvironment('FA_PROVIDERS');
  if (define.isEmpty || define == 'all' || define == '*') return '';
  return '\nbuild: providers restricted to $define (FA_PROVIDERS dart-define)';
}

/// Suffix for the providers section header under a subset build.
String _providerSectionSuffix() {
  const define = String.fromEnvironment('FA_PROVIDERS');
  if (define.isEmpty || define == 'all' || define == '*') return '';
  return ' (enabled in this build: $define)';
}
