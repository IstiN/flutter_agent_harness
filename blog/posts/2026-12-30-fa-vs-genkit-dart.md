---
title: Fa vs Genkit Dart — a client-side agent harness vs a backend flow framework (with receipts)
date: 2026-12-30
description: A side-by-side comparison of Flutter Agent Harness (Fa) and Genkit Dart 1.0.3 — where the code runs, what ships in the box, and the source/docs receipts for every claim.
tags: [fa, agents, genkit, dart, comparison]
author: Uladimir Klyshevich
---

# Fa vs Genkit Dart — a client-side agent harness vs a backend flow framework (with receipts)

Genkit Dart and Fa are both Dart packages for LLM applications, and people
keep asking how they compare. The short version: **Genkit Dart is a
generative-AI flow framework built for a standalone backend; Fa is a
client-first agent harness that runs on the device (or in CI) without a
server.** That is an architectural difference, not a scoreboard — each one
is good at the job its docs describe.

This post is written snapshot-style, with links so you can check every
claim. Snapshot date: **2026-12-30**. Fa links point at
`IstiN/flutter_agent_harness` main at `13c08e9dbd`; Genkit Dart is the
`genkit` package **1.0.3** on pub.dev (published 2026-11-19). If something
below is out of date, the link is the source of truth — and an issue in the
repo is welcome.

## Where the code runs (the big difference)

Genkit's Dart get-started guide is explicit:

> “With Genkit for Dart, your AI logic runs in a standalone backend.”

Its Flutter tutorial repeats the boundary from the client side:

> “Flutter web apps run entirely in the browser, so the Genkit flow always
> runs on a separate backend server.”

So a typical Genkit Dart app is: a Dart backend (Shelf, Cloud Run, etc.)
defines flows and calls models/tools; a Flutter or web client calls those
flows over HTTP. That is a sensible production topology when you want keys
off the device and one shared backend — the docs literally walk you through
the backend-first setup.

Fa inverts that for agent work. The core is a pure-Dart library with no
`dart:io` and no Flutter imports (`lib/` compiles for web), and the CLI,
Flutter desktop/mobile/web app, browser extension, and Outlook add-in are
thin shells over that same core. The web demo at
[fa1.dev](https://fa1.dev) runs the agent in the browser; the CLI runs the
same loop headless on a machine or CI runner; the mobile app runs it on
the phone. No backend server is part of the runtime.

**Receipts:** [Genkit Dart get-started](https://genkit.dev/docs/dart/get-started/),
[Genkit Flutter tutorial](https://genkit.dev/docs/app-frameworks/flutter/),
[Fa README — design contract](https://github.com/IstiN/flutter_agent_harness/blob/main/README.md),
[Fa AGENTS.md — hard architecture rules](https://github.com/IstiN/flutter_agent_harness/blob/main/AGENTS.md).

## Side by side, with links in each row

| Dimension | Genkit Dart (`genkit` 1.0.3) | Fa (`flutter_agent_harness`) |
|---|---|---|
| Primary shape | Generative-AI library + flow framework: `defineFlow`, `defineTool`, `generate`; docs describe a Dart backend plus an optional client. | Agent harness: pure-Dart SDK with an agent loop, tools, sessions, compaction, memory, CLI and native/web shells. |
| Runtime boundary | Standalone backend exposes flows; Flutter calls them over HTTP (and needs CORS). | In-process library + CLI/app; no server required; `ExecutionEnv` abstracts file/process/platform capabilities. |
| Agent-loop primitives | `ai.generate` handles the tool loop; interrupts and `returnToolRequests: true` give explicit control. | Streaming loop with mid-run steering and follow-up queues, lifecycle hooks, model roles/fallbacks, key rotation and 429 mid-turn takeover. |
| Context lifecycle | The flows docs list session-history management and pre/post-processing as work your flow handles. | Token-based auto-compaction, branching JSONL session trees with branch summaries, attached sessions, git-backed long-term memory. |
| Tools | `defineTool` with Schematic input/output schemas; bring your own tool functions; plugin ecosystem for models/providers. | Built-in tool pack: `read`/`write`/`edit`/`ls`/`bash`/`bash_job`, `web_search`/`web_fetch`, `task` subagents, `lsp`, MCP, `checkpoint`/`rewind`, memory tools, `ask`/`request_secret` — plus browser and Outlook surfaces. |
| Schema / codegen | Docs examples use Schematic `@Schema()` and `part 'main.g.dart'`; `schemantic` is a package dependency. | Standard Dart classes/adapters in the core; no `build_runner`/`schemantic` in the root `pubspec.yaml`. Prompts are generated from Markdown files by `scripts/gen_prompts.dart`. |
| Debugging / observability | Genkit CLI + local Developer UI: flows, traces, evals (`genkit start -- dart run`). | Built-in TUI, `/trajectory` ledger and `fa trajectory`, usage/cost ledger, HEP JSONL event stream for supervisors. |
| Keys / security | Backend keeps provider keys off the mobile binary; docs also point to a Firebase AI Logic option for direct Flutter calls. | Local BYOK, read/write/exec approval gates with a critical-bash interceptor, and layered secret redaction. |

**Receipts for the Fa column:**
[agent loop](https://github.com/IstiN/flutter_agent_harness/blob/main/lib/src/agent/agent_loop.dart) ·
[agent state/steering](https://github.com/IstiN/flutter_agent_harness/blob/main/lib/src/agent/agent.dart) ·
[model roles and fallbacks](https://github.com/IstiN/flutter_agent_harness/blob/main/lib/src/model_roles/model_roles.dart) ·
[key rotation](https://github.com/IstiN/flutter_agent_harness/blob/main/lib/src/model_roles/key_rotation.dart) ·
[compaction](https://github.com/IstiN/flutter_agent_harness/blob/main/lib/src/compaction/compaction.dart) ·
[token estimation](https://github.com/IstiN/flutter_agent_harness/blob/main/lib/src/compaction/token_estimation.dart) ·
[session tree](https://github.com/IstiN/flutter_agent_harness/blob/main/lib/src/session/session_tree.dart) ·
[compaction docs](https://github.com/IstiN/flutter_agent_harness/blob/main/docs/compaction.md) ·
[tools](https://github.com/IstiN/flutter_agent_harness/blob/main/lib/src/tools) ·
[approval](https://github.com/IstiN/flutter_agent_harness/blob/main/lib/src/approval/approval.dart) ·
[bash interceptor](https://github.com/IstiN/flutter_agent_harness/blob/main/lib/src/approval/bash_interceptor.dart) ·
[trajectory](https://github.com/IstiN/flutter_agent_harness/blob/main/lib/src/trajectory/trajectory_snapshot.dart) ·
[usage ledger](https://github.com/IstiN/flutter_agent_harness/blob/main/lib/src/usage/usage_ledger.dart) ·
[HEP](https://github.com/IstiN/flutter_agent_harness/blob/main/docs/hep.md) ·
[full tool list for agents](https://fa1.dev/llms.txt) ·
[README — What's inside](https://github.com/IstiN/flutter_agent_harness/blob/main/README.md) ·
[root pubspec](https://github.com/IstiN/flutter_agent_harness/blob/main/pubspec.yaml).

**Receipts for the Genkit Dart column:**
[pub.dev/packages/genkit](https://pub.dev/packages/genkit) ·
[get started](https://genkit.dev/docs/dart/get-started/) ·
[flows](https://genkit.dev/docs/dart/flows/) ·
[tool calling](https://genkit.dev/docs/dart/tool-calling/) ·
[Flutter tutorial](https://genkit.dev/docs/app-frameworks/flutter/) ·
[developer tools](https://genkit.dev/docs/dart/devtools/) ·
[Firebase AI Logic integration](https://genkit.dev/docs/dart/integrations/firebase-ai/).

## What Genkit Dart does better

- **Server-side production topology out of the box.** If you want one
  backend owning provider keys, database access and heavy tools, Genkit's
  flow + HTTP client story is a clean fit. The Flutter tutorial is a
  step-by-step version of exactly that.
- **A visual Developer UI.** `genkit start` runs a local web app for flows,
  traces and evals — useful when you are iterating on prompts and flow
  composition. Fa's trajectory view is in the CLI/Flutter app, not a
  separate web console.
- **Schema-first flows with Schematic.** `@Schema()` + generated `.g.dart`
  gives typed flow inputs/outputs and validation in the Developer UI. If
  your team likes that codegen workflow, Genkit already has it.
- **The Google/Firebase ecosystem.** A backend can call Gemini or other
  plugins through Genkit, and the docs show a Firebase AI Logic path for
  direct-from-Flutter calls when you do not want a standalone backend.

## What Fa does better for an agent harness

- **Local-first, no backend.** The agent loop runs where the user is: on
  the phone, in the browser tab, on the desktop, or in a CI step. That
  makes offline-capable and BYOK workflows natural.
- **Harness primitives, not just model calls.** Mid-run steering/follow-up
  queues, token-based auto-compaction, branching JSONL sessions, model
  roles with fallbacks/key rotation, and explicit approval gates are part
  of the core — the places where an agent loop usually gets rewritten.
- **Tools already in the box.** Shell, git, Python/QuickJS/SQLite
  sandboxes, file editing, LSP, MCP, subagents, browser automation and an
  Outlook add-in surface are shipped behind one tool/approval system. You
  can still add your own tools, but you do not start from zero.
- **No schema codegen for core tools.** Tool schemas are ordinary Dart
  classes/maps; the prompt files are versioned Markdown outside the Dart
  code (`prompts/` + `scripts/gen_prompts.dart`).

## Pick your default

- Choose **Genkit Dart** when you are building a server-hosted AI product:
  a Dart backend owns secrets and tools, clients call flows over HTTP, and
  you want Genkit's Developer UI and flow/schema conventions.
- Choose **Fa** when the agent itself must live on the client/device or
  in a CLI/CI process: local models or BYOK, offline operation, rich
  agent-loop controls, built-in tooling, and one core shared by mobile,
  desktop, web and terminal.

They can even meet in the middle: a Fa client can call a remote service
through tools, and a Genkit backend can be one of those services. The
question is not which package “wins” — it is which side of the network
your agent loop should live on.

**Corrections welcome:** if a Genkit or Fa link above no longer says what
this post quotes, open an issue in
[IstiN/flutter_agent_harness](https://github.com/IstiN/flutter_agent_harness/issues)
with the link and date — the receipts are the point.
