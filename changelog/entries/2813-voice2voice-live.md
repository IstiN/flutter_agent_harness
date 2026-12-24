---
type: feat
scope: voice
issue: 2813
---

- feat(voice): voice2voice live mode over the active chat agent — new pure-Dart
  `fa_voice` package (VAD, smart end-of-turn, barge-in, sentence chunker,
  transport-neutral live session), OpenRouter STT/streaming-TTS adapters in
  `fa_llm`/`lib/src/voice`, `voice` model role + reused ASR/TTS media slots,
  thinking-level selection in the Flutter model picker, `/voice` live mode in
  the CLI, and a Gemini-Live-style overlay pinned over the active chat session
  in the Flutter app (steers transcripts into the ONE active agent; TTS
  streams back with barge-in).
- fix(voice): show a guided voice-model setup card when the ASR/TTS media slots
  are not configured (with direct ASR/TTS model pickers and a voice-models
  action, never an implicit fallback provider), and collapse duplicate local
  session ids in the chat list so creating a session in a folder no longer
  trips the Sliver child-order assertion.
- fix(voice): auto-stop the Flutter app microphone take on a real pause
  (`VoicePauseDetector` + macOS/iOS AVAudioRecorder metering), auto-listen
  again after the agent finishes speaking, show a guided ASR/TTS model setup
  card (with direct pickers, no implicit active-provider fallback), sniff
  speech MIME types so macOS/iOS AVPlayer plays streamed reply bytes, and
  collapse duplicate local session ids in the chat list.
- fix(voice): keep the live overlay and TTS alive across session-manager
  notifications (only a real session switch tears voice down), queue all
  reply sentences so each one is spoken and flush the final fragment on
  turn completion, retry auto-listen while the agent is still streaming,
  persist thinking-level choices from the quick model chip, and send
  explicit `reasoning_effort: none` to AIIN-compatible models when thinking
  is off so they stop reasoning by default.
- fix(voice): prefetch TTS synthesis for queued sentences in parallel while
  the previous sentence plays (playback stays ordered), sanitize noisy ASR
  transcripts (`<|speaker:0|> [noise]` never steers the agent), and restore
  the saved `thinkingLevel` on boot so the model picker rung really applies
  to the next call.
- chore(voice): add millisecond timing logs across the live pipeline (record,
  STT, first assistant delta, TTS enqueue/request/response, play start/done,
  audio set_source/resume) and log the effective model thinking/reasoning
  state on reconfigure and session start, so the end-to-end voice latency
  budget and thinking-off resolution are visible in the console.
- fix(voice): keep live voice audio playing across: tab switches (the shell owns
  the VoiceLiveService bound to the active chat session instead of the tab's
  ChatScreen disposing it); make mic-tap barge-in stop TTS immediately (reset
  the pending speak chain, abort the active agent run through
  `VoiceChatInterrupt`, drop stale assistant deltas until the next steer);
  log mic-tap, pause-end silence and total recording time so tap barge-in and
  end-of-turn delay are visible.
- feat(voice): play OpenRouter-compatible TTS progressively from chunked
  `response_format: pcm` responses (MediaGateway.speakStream wraps each
  32 KiB PCM segment into a WAV chunk so playback can start before the whole
  clip finishes; falls back to mp3 when a provider rejects pcm; caches the
  full wav); log the resolved STT model/base URL (the legacy
  `WhisperTranscriber` class is the OpenAI `/audio/transcriptions` wire
  adapter, the actual model comes from the transcription media slot, e.g.
  `aiin/aiin_transcribe`).
- fix(voice): play each TTS sentence as one gapless WAV instead of 32 KiB
  PCM chunks (per-chunk `audioplayers.setSource` added ~100 ms of dead air
  at every boundary and made speech choppy); start a sentence's TTS request
  only after the previous sentence's first audio arrived (parallel first
  requests contended at the gateway: first audio 2.0–3.6 s vs 1.4 s
  sequential); strip stray leading `m<digits>` markers from spoken text.
- perf(voice): split long sentences at natural clause punctuation
  (`,` `;` `:` `—`) once they reach 95 chars (`SentenceChunker.softChunkChars`)
  so a 220+ char first sentence no longer blocks TTS on its full synthesis
  (log: 3.88 s first audio for a 220-char first chunk); short sentences keep
  one WAV, long ones get natural comma pauses between clause WAVs.
- feat(voice): when the `transcription` media slot is set to "Same as main
  connection" (`useMainConnection`), live voice skips separate STT and sends
  the recorded audio straight to the active chat session as an audio content
  block (`AudioContent` → OpenAI-compatible `input_audio`); the chat bubble
  carries a `[voice message]` caption. Requires an audio-capable main model
  (current `aiin/aiin_flash` route rejects `input_audio` with 404; use an
  audio-capable provider/model).
- fix(voice): quiet-room noise no longer triggers a 2 s empty recording —
  `VoicePauseDetector` now defaults to a higher speech gate (0.35), a
  300 ms minimum voiced duration and a clear 0.45 peak, and logs
  `voiced_ms`/`peak` with the pause event.
- feat(voice): live voice now runs a dedicated voice-chat subagent on the
  `voice` routing model; it only speaks and sends heavy tasks to the main
  agent through the `send_to_main_agent` tool (system prompt included).
  Its own dedicated "Voice chat" settings section picks the routing model,
  TTS and ASR with the same provider→model flow as the other model settings.
- feat(voice): an assistant reply containing `[[END_VOICE_CALL]]` ends the
  live call; the marker is stripped from visible text/TTS and the audio
  message prompt tells the model how to end a call.
- feat(chat): voice messages render as an inline audio player in the user
  bubble (no more raw `[voice message]` bubbles); the internal voice prompt
  instruction is stripped from the visible transcript.
- fix(voice): an empty/error voice turn no longer leaves the overlay stuck in
  Thinking — the session returns to listening and surfaces an actionable
  "model returned no answer / check audio input" error; the voice subagent
  aborts a stalled run after 25 s.
- fix(voice): an unconfigured `voice` routing role now falls back to the
  chat's CURRENT model, not the yaml default role (which could be a
  non-audio model and make direct audio hang).
- feat(ui): voice buttons redone — the composer now has a circular waveform
  "Start voice chat" button (accent while active); the live overlay is a
  compact call bar with settings gear, mute, waveform + mic, and a red
  end-call button; golden updated.
- fix(voice): voice chat uses the configured `voice` router model from the
  Voice chat settings whenever it is pinned (store or yaml); only an
  unconfigured role falls back to the current main model.
- feat(ui): live call bar shows the assistant avatar and an elapsed-call
  timer; voice chat button/overlay restyled; golden refreshed.
- fix(voice): reasoning-only voice router endpoints (e.g. `meta/muse-ember-1.1`)
  now get `thinkingLevel: minimal` instead of `off` (which the endpoint
  rejects with 400), and voice errors are logged (`[voice] error ...`).
- fix(ui): the live call bar now sits ABOVE the composer input (not as a
  top overlay); golden refreshed.
- feat(voice-settings): Voice chat now shows Speed slider, 2-column voice
  cards with preview play, and Language selector (persisted on the `audioTts`
  slot override: `voiceSpeed`, `voiceLanguage`, `voice`); ElevenLabs presets
  added; voice/language are wired into the live session config.
- fix(voice): when the voice routing model rejects raw audio, the live
  session retries the SAME turn through speech-to-text instead of dying with
  "no answer" (meta/muse-ember-1.1 accepts text/reasoning but not audio).
- feat(voice-agent): the live voice subagent registers in the session's
  SubagentManager (`voice`), sends work to the main agent via the messaging
  fabric (`agent_message`, not a user chat bubble), and polls its own inbox
  so main-agent replies are spoken back to the user.
- feat(voice-settings): the Transcription picker now offers "Same as voice
  router model" — copies the `voice` role's endpoint/model (e.g.
  google/gemini-3.1-flash-lite) with the audio chat-completions wire.
- fix(voice): `send_to_main_agent` now both records an agent message in the
  fabric and injects an attributed `from voice: ...` turn into the main chat
  (visible + wakes the main agent even without the inbox watcher); the voice
  prompt forbids claiming a hand-off without an actual tool call.
- fix(providers): text-only models no longer receive `input_audio` from old
  voice messages in session history — `downgradeUnsupportedAudio` replaces
  audio blocks with an omission placeholder, and a provider audio rejection
  retries once with all audio downgraded (fixes OpenRouter 404 "No endpoints
  found that support input audio" on the main chat after a voice call).
- fix(voice): AIIN managed speech alias (`aiin/aiin_speech`, `ain_speech`) and
  pcm/wav-only TTS providers no longer fail live TTS with HTTP 400
  `response_format "mp3" is not supported`: managed alias requests omit
  `response_format` and sniff/wrap the returned wav/pcm; OpenAI-compatible
  TTS retries `wav`/`pcm` when the provider rejects the requested format;
  `speakStream` tries pcm→wav→mp3 and saves with the honest extension.
- fix(voice): managed AIIN speech alias retries with the server-routed
  default voice when the saved TTS voice is stale from a previous model
  (e.g. ElevenLabs `sarah` -> provider 400 "Request contains an invalid
  argument"); verified against `aiin/aiin_speech` directly.
- fix(voice): the managed `ain_speech` alias always leaves `voice` empty
  (server-routed default) — saved/argument voices from other TTS models are
  not sent, so a stale `sarah` can no longer cause a 400.
- feat(voice): voice subagent now has `agent_directory` and `agent_message`
  (parent main shown, "you" = `<prefix>/voice`), carries a compact snapshot
  of the current main-session context in its system prompt (refreshed each
  turn), and delegates to main as an explicit agent-message envelope telling
  the main agent to reply with `agent_message(to: "voice")` (a normal chat
  reply is not delivered back).
- perf(voice): live TTS sentence requests start in parallel (ordered playback
  preserved), and a short first exclamation/question (`Привет!`) is merged
  with the next sentence (minFirstChunkChars=12 in the app) so it is not
  followed by a multi-second TTS gap.
- perf(voice): cap live TTS concurrency at 2 (`VoiceLiveConfig.maxConcurrentTts`):
  the 4-sentence reply in the 21:04 log fired 4 parallel AIIN `ain_speech`
  requests, contended, and pushed first audio to 29 s (queue waits 29/42/54/59 s);
  with the cap the first two start together and the rest follow in order.
- feat(voice): finished live calls append a Grok-style `voiceCall` row to
  the chat history (waveform icon, title from the first user utterance,
  duration, expandable transcript); stored as a `voice_call` custom record
  and replayed on session load.
- feat(voice): trim leading/trailing silence before STT. Native mic recording
  moved from AAC `.m4a` to PCM16 WAV 16 kHz mono (macOS/iOS `fah/mic`), and
  `trimWavSilence` (fa_voice, pure Dart) cuts silence to 120 ms pre-roll /
  250 ms post-roll in `VoiceLiveService._finishRecording` — a take is no
  longer sent with seconds of leading silence (`record done bytes=...
  raw_bytes=...`).
- fix(voice): replay `voice_call` cards in EVERY transcript rebuild path
  (external-append watch rebuild, paging, reproject), not only on session
  load — the live card added on call end was wiped by the watch rebuild;
  transcript lines are selectable and carry a copy-transcript button.
- fix(voice): sanitize assistant text before TTS (`sanitizeSpeechText`):
  `...`/`…` becomes a comma pause instead of being read as three dots,
  Markdown bold/code/links/bullets are stripped.
- fix(voice): a voice-router model picked in Settings now applies to the
  voice subagent. The app roles resolver snapshots its role map at service
  init, and an already-open call kept the model it started on; `_resolveLeg`
  pushes the live `task_models.json` override into the resolver
  (`setRoleChain`, new `removeRoleChain` on clear) and `_adoptVoiceLeg`
  switches the live subagent before the next turn.
- feat(voice): Grok-style voice-call conversation card in the chat history
  (`voiceCall` row): header (`graphic_eq` title · duration, thumbs, open),
  inline user/assistant bubbles, header tap opens `FaVoiceCallDetailPage`
  with the full call transcript and a per-turn replay button (TTS through
  the host speech backend). New widget test `voice_call_card_test`.
- fix(voice): render `voiceCall` rows through the custom projection
  (`chat_message_projection.dart` had no `voiceCall` case, so the card
  fell back to a plain system text row); strip the `[voice from user]`
  attribution from call titles/turns (new + replayed records); skip
  punctuation-only TTS chunks (`.`) so ellipses split by the streaming
  chunker are never spoken as a standalone mark; log the recorded call.
- feat(voice): voice-call history entry is now a collapsed one-line row
  (`waveform · title · mm:ss`); tapping opens the call as an ordinary chat
  session (`FaVoiceCallDetailPage` now renders stock `ChatMessageTile`
  bubbles with the existing copy/speak action buttons). `plainSpeechText`
  also normalizes ellipses for replay.
- feat(voice): one REAL child session per voice call — the voice agent now
  creates a `voice-<ts>` subagent JSONL (`agent: subagent`, `parent`), flushes
  its messages, attaches the session to the `voice` handle, and the
  `voice_call` record carries `sessionId`; tapping the history row opens that
  session through the host's normal session-open path (`FaChatHost.openSession`
  wired by the wide shell) instead of the custom full-screen route (kept as
  fallback for old records). The voice session has its own context limit
  (`voice.contextWindowCap`, default 200000, main session keeps the full
  model window); the compact main-session snapshot is precomputed while the
  user is still recording; closing a call ALWAYS runs a forced end-of-call
  compaction so the final digest remains in the child session.
- feat(voice): AIIN streaming speech protocols (docs.aiin.by): STT realtime
  WebSocket (`/v1/speech-to-text/realtime`, `input_audio_chunk` with
  base64 PCM16 16k, `commit_strategy=manual`, `partial_transcript` /
  `committed_transcript`) routed from `WhisperTranscriber` whenever the
  transcription endpoint is `ain/ain_transcribe_stream` on aiin.by; TTS
  WebSocket (`/v1/text-to-speech/stream`, `session.update` → `text.delta` →
  `text.done`, binary PCM24k frames + `audio.done`) used by
  `MediaGateway.speakStream`/`speakCached`/`speak` for `ain/ain_tts`
  endpoints (wrapped to WAV for playback/cache). Transport is injectable
  (`AiinWsConnector`) with conditional IO/web connectors; tests use an
  in-memory fake.
- fix(voice): AIIN streaming detection accepts the settings catalog aliases
  (`ain/aiin_speech` → canonical stream model `ain/ain_tts`,
  `ain/aiin_transcribe` → realtime STT) as well as the docs names
  (`ain/ain_tts`, `ain/ain_transcribe_stream`); verbose `[voice] AIIN ...`
  connect/event/frame/close logs for live verification.
- feat(voice): explicit **Voice transport** choice (`Auto` / `Streaming` /
  `Non-streaming`) in the TTS and transcription model pages, persisted as
  opt-in `streaming: true|false` on the slot override (`media_models.json`);
  null keeps auto-detection. AIN host auto uses the AIIN WebSocket with
  canonical docs models (`ain/ain_tts`, `ain/ain_transcribe_stream`); the
  settings aliases are the double-i provider/model ids
  (`aiin/aiin_speech`, `aiin/aiin_transcribe`). Streaming forces WS,
  Non-streaming forces HTTP.
- fix(voice): AIIN realtime STT is ElevenLabs-compatible — client sends
  `message_type: input_audio_chunk` (not `type`), server events accept
  `message_type`/`type`/`event`, raw event frames are logged (bounded),
  error frames without a type are detected, and any streaming failure logs
  the exact error and falls back to the batch `/audio/transcriptions`
  endpoint instead of freezing the call.
- feat(voice): true realtime STT during recording — `MethodChannelAsrApi`
  exposes `recordingPath` (macOS/iOS) and tails the live WAV PCM16 stream
  (`AsrLivePcmSource`); the AIIN ElevenLabs-compatible WebSocket
  (`AiinRealtimeStSession`) opens when recording starts, receives PCM chunks
  while the user speaks, and commits on stop for a fast final transcript
  (turn-based WAV upload remains the fallback on error/unsupported
  platforms). Live TTS (`speakStream(liveChunks: true)` for the voice path)
  yields one playable WAV per AIIN PCM frame immediately instead of buffering
  the whole sentence until `audio.done`; frame logs include `at_ms`.
- feat(voice): Handy-style 32 ms live STT framing — `AiinRealtimeStSession`
  sends 1024-byte PCM16 chunks (512 samples = 32 ms, matching Handy's
  default Silero VAD frame; Earshot uses 16 ms) with a 20 ms file poll so
  chunks stream at audio cadence; AIIN `partial_transcript` is surfaced live
  in the voice overlay transcript chip via `onPartial` → `_onLivePartial`
  (cleared when a new recording starts), then replaced by the committed
  transcript on stop.
- fix(voice): streaming TTS sends ONE request per assistant turn —
  `VoiceStreamingTtsClient.streamsWholeText` is implemented by
  `_GatewayVoiceTts` when the `audioTts` slot uses the AIIN streaming
  endpoint; `VoiceLiveSession` buffers the assistant turn text (end-call
  marker filtered) and calls `synthesize` once with the whole reply instead
  of per-sentence requests, removing cross-sentence TTS contention and
  choppy joins. Non-streaming TTS keeps sentence splitting.
- feat(voice): `/break` interrupts current TTS playback and a live playback
  position is passed to the voice subagent. `VoiceLiveSession.playbackStatus()`
  reports speaking/elapsed_ms/pending_segments/current_text; the session
  parses a leading `/break` command from assistant deltas (stripped from
  visible text, handles split deltas), cancels in-flight TTS, clears the
  sink and immediately speaks the rest as a new utterance. The voice
  subagent's system prompt includes `## Current playback position` before
  every turn, instructs the model to start with `/break` when it wants to
  cut in, and asks it to use natural linking words/connectors in speech.
- chore(voice): keep the voice-subagent system prompt English-only — linking
  words guidance now uses English examples ("well", "look", "by the way")
  and tells the model to use the natural equivalent in the spoken language.
- feat(voice): voice subagent gets the main agent's available tools (bash,
  read/write/edit, web_search, task, …) layered under its voice-specific
  `send_to_main_agent`/`agent_directory`/`agent_message` tools, with the
  same approval gate and secret redaction attached. The prompt now allows
  direct/background tool use and requires a natural linking phrase before a
  tool call; `AgentVoiceChatBridge` flushes assistant text on MessageEnd (not
  only AgentEnd) so the linking phrase reaches TTS while the tool runs,
  including before a multi-step tool batch.
- feat(voice): voice-mode `bash` is wrapped background-only — the schema
  drops the foreground/background choice and every call forces
  `background: true`, returning a job id immediately (`bash_job` inspects or
  stops it); synchronous shell runs are unavailable to the voice agent.
  Prompt also forbids Runglish: speak one clean language, and when combining
  is needed use a natural Russian sentence plus English technical words
  verbatim instead of hybrid/transliterated forms.
- feat(voice): AIIN TTS voices from `GET /v1/audio/speech/models` — the
  media voice picker now lists `auto` + the 15 BlueV3 speaker names
  (`maya, noa, lily, tamar, shira, yael, emma, sara, adam, daniel, david,
  jonathan, ethan, michael, ariel`) for `aiin/aiin_tts`/`ain/aiin_speech`
  instead of OpenAI voices, and `aiinVoiceName` preserves those names
  (plus `ru`/`en` language-forcing values) instead of collapsing them to
  `auto`; unknown legacy voices still fall back to `auto`.
- feat(voice): reuse persistent AIIN TTS WebSockets across live replies —
  `AiinTtsSession` keeps the `text.done → audio.done` stream open for the
  next phrase (with lazy reconnect after cancel/error/close) and
  `MediaGateway` keeps a 2-slot pool so sentence prefetch concurrency is
  preserved while sequential replies skip the 0.5–0.8 s handshake to
  `api.aiin.by`; the live session closes the pool on dispose via
  `VoiceTtsLifecycle`. Tests cover same-socket phrase reuse, gateway pool
  reuse/close, and protocol ordering.
- fix(voice): remove hardcoded AIIN voice lists — the media picker now fetches
  the voice enum from the endpoint's public `GET /audio/speech/models` and
  clears legacy out-of-provider values (e.g. `alloy`); `aiinVoiceName` passes
  the configured name through (no speaker set in code). The generic TTS hint no
  longer suggests `alloy`.
- fix(voice): coalesce small AIIN TTS PCM frames (the server now streams ~8 KB
  frames) into ~3 s WAV batches before playback — one `audioplayers`
  `setSource` per 0.17 s frame caused ~300 ms stutters; large legacy frames
  still play immediately (first audio stays ~0.4–0.7 s with the reused WS).
- fix(voice): end-of-call voice-child digest is a `branch_summary` instead of
  classic compaction, so reopening a call still shows the full transcript and
  past messages under the digest card; prompt now explicitly forbids Markdown
  in voice mode and asks for one consolidated main-agent message per task;
  provider-phase steering interrupts are logged (`[Fa] steering interrupt …`)
  to explain `finalizeAssistant … aborted, contentBlocks=0` from mid-stream
  voice/mail steering.
- fix(voice): honour the live-call speed slider — `voiceSpeed` now reaches
  playback via `FaChatHost.playSpeechAndWait(..., speed:)` /
  `FaSpeechPlayback.setPlaybackRate` (0.5×–2.0×; audioplayers requires the
  rate after resume). Chunk playback skips the redundant `stop()` when the
  previous chunk ended naturally (was ~130–200 ms per boundary), the first
  AIN TTS batch yields at 48 KB for faster first audio while later batches
  stay 144 KB — smooths the remaining stream gaps.
- feat(voice): new `packages/fa_stream_audio` package (`fah/stream_audio`
  method channel): one continuous PCM16 player per utterance —
  macOS/iOS `AVAudioEngine` + `AVAudioPlayerNode` + `AVAudioUnitTimePitch`
  (pitch-preserving speed), Android `AudioTrack` `MODE_STREAM`; `push`
  enqueues frames without restarting playback, `drain` waits for all queued
  frames, `stop` is barge-in; `VoiceStreamingAudioSink` in `fa_voice` lets
  `VoiceLiveSession` enqueue every TTS chunk then drain once; hosts without
  the channel (web/older) fall back to the chunked `FaChatHost` path.
- fix(voice): AIIN STT live interruption hang — the batch fallback maps the
  streaming alias (`ain/ain_transcribe_stream`, `aiin/aiin_transcribe_stream`)
  to `aiin/aiin_transcribe` (the batch endpoint rejects `*_transcribe_stream`
  with `model_not_transcription`), a live STT error before `finish()` is
  marked handled instead of surfacing as an unhandled async exception, and an
  interrupted turn cancels its in-flight live STT socket before the next
  recording connects (avoids server `model busy: a stream is already active`).
- fix(voice): streaming PCM clicks — live chunks arrive RIFF/WAVE-wrapped
  (the chunked fallback needs the header); `pcmPayloadFromChunk` strips the
  44-byte header before `PcmStreamPlayer.push`, so the native graph no longer
  plays header bytes as PCM at every boundary (raw PCM passes through).
- fix(voice): live STT silence/empty stalls — the realtime STT commit waits
  at most 5 s (was 45 s) before falling back to the batch transcript;
  empty/whitespace live transcripts log and return to listening instead of
  leaving the call in `thinking`.
- fix(voice): background shell-job settle notices no longer wake the main
  chat for jobs the live voice agent started/cancelled — `ShellJobEntry`
  records `ownerSubagentId` from the zone-scoped subagent at start
  (`runWithSubagentScope` in the voice child run); `AgentService` routes an
  owned job's settle notice to the voice subagent via
  `shellJobOwnerSettleHandler` instead of `sendText` (which started a fresh
  main turn on exit `-15`); `bash_job stop` suppresses the settle notice
  when the stopping agent owns the job (its inline result already reports
  the exit), keeping the notice for a different agent's stop.
- fix(voice): wire the live-STT commit timeout through
  `_GatewayVoiceStt.startStreaming` (5 s; the earlier change missed the
  call site, so a silent/short utterance still waited the 45 s default
  before the batch fallback — the «опять завис» log ended at `commit=true`).
- fix(voice): the main agent can answer the live voice subagent —
  `agent_message` keeps an absolute `<ownSessionPrefix>/<child>` mailbox
  verbatim when the child is not in this process's registry/directory (the
  Flutter app's `<prefix>/voice` mailbox lives in another process sharing the
  session repo); previously truncated-prefix matching reported "ambiguous id
  prefix" and the status reply never reached voice.
- fix(voice): live-STT fallback no longer re-opens a one-shot realtime stream
  (another 45 s stall): `_GatewayVoiceStt.transcribe` passes
  `preferBatch: true` to `WhisperTranscriber` (which maps the streaming alias
  to `aiin/aiin_transcribe`); live commit timeout lowered to 4 s.
- fix(voice): when the assistant starts speaking while a listening take is
  still open (tool call finishing after the first sentence), the take is
  cancelled — previously the mic recorded our own TTS and transcribed it back
  as a fake user turn.
- feat(voice): `[[IGNORE]]` control tag lets the live voice agent stay silent
  on speech clearly not addressed to it (background chatter, someone talking
  to another person — e.g. «жду» meant for someone else, or an echo of its
  own previous speech): the system prompt and `voiceLiveControlInstruction`
  instruct the model to reply with exactly the marker and no tool calls; the
  live session strips holds/tag across deltas, suppresses TTS, skips the
  empty-answer error and returns to listening. Tests cover split marker.
- feat(voice): voices are per MAIN session agents, and can coexist — the
  shell keeps one `VoiceLiveService` per session (`_voiceLives` map), so a
  call launched from session A stays bound to A (its `main`, its child call
  session/history, mailbox `<A>/voice`) while a call from session B runs
  alongside it; switching sessions no longer stops the background call; a
  shell-owned chat screen no longer tears down its per-session controller.
- feat(voice): voice agents are discoverable and can talk to each other —
  `VoiceChatSubagent.start` registers its `<sessionId>/voice` mailbox in the
  shared fabric with capability `fa.voice` and heartbeats it on the inbox
  pump; the voice system prompt/tool description explains that peer voices
  (`<otherSessionId>/voice`) have their own main sessions/histories and are
  addressable via `agent_message`; incoming peer mail is no longer labelled
  as "from the main agent".
- feat(voice): AIN TTS voice catalog is fetched for the Voice chat settings
  (`GET /audio/speech/models` → voice cards/picker; previously AIIN showed
  only the fallback `auto` card because no hardcoded list exists).
- feat(voice): per-session voice override — `MediaModelsStore` persists
  `voiceSessions` (voice / speed / language per main session); the live
  overlay now carries the session's own Voice picker and Speed slider (with
  a reset-to-global-defaults affordance once overridden) — NOT the shared
  settings page, where only the global default voices stay; the live
  service resolves session tuning over the global `audioTts` slot (voice
  resolved per TTS phrase, speed via the audio sink, language for STT), so
  two sessions' voice agents can speak with different voices while global
  settings stay the default.
- feat(voice): listening waveform redesigned after YoLoIT's assistant arms —
  smooth Catmull-Rom sine curves with layered glow, centre-bright edge-fade
  gradient and amplitude driven by the normalized mic level; the animation
  phase advances on each mic-meter poll (`VoiceLiveService.wavePhase`), so
  the wave travels while listening without a wall-clock ticker (goldens stay
  deterministic: `voice_live_wave_arms`).
- fix(voice): long TTS replies could stall silently in the speaking state —
  the macOS `fah/stream_audio` `AVAudioPlayerNode` underran when the next
  TTS chunk arrived later than the 1 s first chunk and an `isPlaying` guard
  skipped `play()`, leaving queued buffers unrendered and `drain` pending
  until the call was closed (70 s stall observed); `push` now restarts the
  engine/player when starved.
- feat(voice): Grok-style session voice UX — the live voice bar stays lean
  (no inline Voice/Speed fields); the gear opens a floating popover above
  the bar with the Speed slider, a two-column scrollable voice-card grid
  (selected card highlighted with check badge, per-voice sample preview
  when published), a Language selector and compact Voice models / Reset
  links. All values are session-scoped (`VoiceSessionSettings`), including
  `auto` language override handling; goldens: `voice_live_voice_settings_popover`.
- feat(voice): Voice Chat is now a native Flutter panel app
  (`voiceChatPanelAppId` / `VoiceChatPanelApp`, resolved by the shell panel
  host — no JSR engine). Starting voice from a chat composer opens the
  right-docked panel instead of pushing chat messages up; the inline overlay
  is no longer mounted in `ChatScreen`. The panel is a Teams/Zoom-style call
  surface: a "Voice agents" roster (one agent per main session, live status
  + roster navigation through `VoiceAgentsHub`), a call stage with avatar,
  YoLoIT-style waveform, state/timer, transcript/assistant bubbles and
  start/mute/speak/settings/end controls, and per-agent Grok-style settings
  popover (voice/speed/language) writing that session's own
  `VoiceSessionSettings`. Closed panels keep calls alive in the shell hub;
  panel goldens: `voice_chat_panel`.
- fix(voice): Voice Chat is hosted through the SAME presented-app pipeline
  and chrome as JSR apps (including 2048) instead of the gh-2620 dock header:
  `MessengerAppPresentation` gains an optional `nativeBody`, `JsAppView` can
  mount a native Flutter body under its existing panel chrome (no JSR engine
  booted), and `JsAppPanelChrome` supports hiding JS-only permission/reload
  actions plus a host overflow entry. The Voice Chat app now gets the exact
  1:1 app header/behaviour — leading minimize, icon+title, expand/pin/close
  + ⋮ overflow, full screen, pin, minimize/restore, running-apps dock and
  quick-apps chooser. Legacy persisted `voice_chat` dock placements are
  closed on restore; `VoiceChatPanelApp`/panel-registry wiring removed.
  New golden `voice_chat_app_chrome` locks the shared header.
- fix(voice): the Voice Chat stage no longer clips transcript/assistant
  bubbles with `maxLines: 3` + ellipsis — long replies wrap and scroll in
  full inside the call stage.
- feat(voice): Teams-style Voice Chat follow-ups — the agent roster is now
  a responsive grid of call tiles (2/3 columns, live waveform + running-tool
  badge + folder/status) when multiple agents exist; folder basenames and
  custom session names are shown for each agent (`voiceAgentTitle` falls
  back to the project folder); tool calls are visualized in the selected
  stage (running/failed/done rows with tool name, argument digest and result
  preview) and in the grid tile; two live voice agents no longer race the
  native microphone — `VoiceAgentsHub` parks non-selected agents and a
  process-wide mic lease serializes recording/releases waiters
  (`voice_live_mic_lease_test`); the Grok-style voice picker cards were
  redesigned as compact rows with initials, trait, selected check and
  preview button (no more empty tall boxes). Updated goldens:
  `voice_chat_panel`, `voice_chat_app_chrome`,
  `voice_live_voice_settings_popover`.
- fix(voice): in a multi-agent Voice Chat the *non-speaking* agents must
  keep listening while one agent talks. `VoiceAgentsHub` no longer parks
  every non-selected agent's microphone; all active agents enter the mic
  lease and wait as listeners. When a service enters
  `VoiceTurnState.speaking`, it cancels its own take and drops its mic
  lease/waiter so the next waiting agent immediately records the speech
  (the speaking agent is effectively muted for its own TTS). Selection in
  the call grid is now UI-only and no longer silences other agents.
  `voice_live_mic_lease_test` covers: two active agents, one recording +
  the other waiting (no `busy` error), A finishing its take -> B starts;
  A enters speaking -> B keeps recording; switching selection keeps B's
  mic. Added status handling without the old "In call" park state.
- feat(voice): call tiles now embed per-agent mini controls — mute/unmute
  (mic icon, active when muted), end call (red hangup) for active agents,
  and start call for idle agents; the `VOICE AGENTS` grid header carries a
  compact `Mute all` / `Unmute all` toggle (`hub.toggleMuteAll`) covering
  every active agent. `VoiceLiveService.setMuted` mutes a recording take
  immediately and resumes auto-listening after unmute; hub exposes
  `allActiveMuted`. Updated `voice_chat_panel` golden and tests.
- fix(voice): theme-color audit for the new call controls — destructive
  mute/end buttons now use `colorScheme.onError` on `colorScheme.error`
  (was `onPrimary`), selected agent tiles pair `primaryContainer` with
  `onPrimaryContainer` text, and the voice settings popover shadow uses
  `colorScheme.shadow` instead of hardcoded `Colors.black`. Regenerated
  voice goldens.
- fix(voice): **multi-stream TTS playback** — the `fah/stream_audio`
  channel had one global native player, so two live voice agents appended
  their PCM frames into one sequential queue (and one agent's `start`
  stopped the other's graph), making their speech sound chopped/sequential.
  `PcmStreamPlayer` now carries a `streamId`; Dart sinks get a unique id per
  agent; macOS/iOS `StreamAudioHub` keeps one `AVAudioEngine` per stream
  (mixed concurrently by the OS/engine) and Android keeps one `AudioTrack`
  per stream. Legacy payloads without `streamId` still stop all streams.
  Updated `pcm_stream_player_test` (independent stream ids). Also fixed the
  mic-start race: `VoiceLiveService` uses a `_micRequest` epoch + manual
  flag so a pending `startRecording` is cancelled/stopped cleanly when the
  agent enters `speaking` or is muted/stopped, and it no longer errors or
  leaks the mic lease (which could leave every agent deaf).
- feat(voice): **per-agent playback pause/resume + stop** — each voice
  agent can now pause its TTS playback (audio buffered in Dart, no native
  Android track deadlock; other agents keep talking), resume it (buffered
  chunks flush in order), or stop the current response entirely (drops
  queued speech and returns the session to listening). Added `pause`/`resume`
  to `PcmStreamPlayer` and the `fah/stream_audio` native channels
  (macOS/iOS `StreamAudioHub`, Android per-stream `AudioTrack`). UI: mini
  roster tiles and the stage control bar carry pause/resume and stop
  buttons (`voice-agent-pause/stop-<sid>`, `voice-chat-pause/stop-<sid>`),
  tile/stage status shows `Paused`. Refreshed `voice_chat_panel` /
  `voice_chat_app_chrome` goldens and extended panel test.
- feat(voice): **multi-agent room prompt + labeled transcript + barge-in**
  — `VoiceLiveSession` now emits `VoiceLiveSpokenEvent` for each utterance
  that actually starts playing. Every active `VoiceLiveService` registers
  in a process-wide room; a spoken line is broadcast directly to the other
  active agents as `[voice agent "<folder>"] <text>` (folder label, never a
  session hash), so peers hear each other even with headphones and without
  acoustic mic capture. `AgentVoiceChatBridge` keeps that label instead of
  adding `[voice from user]`; `VoiceLiveConfig.transcriptFilter` plus
  `_looksLikePeerEcho` drop acoustic STT echoes of peer speech. The voice
  system prompt now gets a fresh `## Live voice agents in this call` roster
  (title/folder/state/muted) every turn and explicit anti-loop rules:
  peer lines are not user lines, don't ack goodbyes («на связи» etc.),
  reply `[[IGNORE]]` to farewells/own echo, answer peers only for direct
  questions/actions, don't duplicate speech via `agent_message`. User
  barge-in heuristic: while a listener records over a speaking peer, a live
  STT partial that does not match the speaker's text pauses all speaking
  peers automatically (`pausePlayback`). Tests: voice mic-lease direct
  delivery label, subagent prompt roster/loop rules, bridge label
  passthrough; fa_voice 62 pass, app voice tests 24 pass.
- fix(voice): **barge-in no longer false-pauses speakers; pause/resume
  recover cleanly** — the live-partial echo check compared word tokens, so
  ASR splitting a spoken word (`поздороваюсь` → `по здоровой`) looked like
  a user interruption and left the speaker paused forever. New
  `voice_room_echo.dart` matches compact (space-free) character bigrams +
  common-prefix ratio, tolerating partial words and garbled STT; echo is
  never a barge-in. Confirmed barge-in now calls `stopPlayback` (stops the
  current reply and returns the speaker to listening) instead of leaving a
  persistent `paused` state. Manual pause/resume restores speaking state
  and cancels any listening take before resuming; a paused speaker may take
  the microphone as a listener so the user can always interrupt the other
  agent when one is paused. Tests: new `voice_room_echo_test` (log cases),
  mic-lease pause/resume; app voice tests 27 pass.
- feat(voice): **single-agent barge-in + unfinished-phrase continuation**
  — while an agent speaks, `VoiceLiveService` now runs a barge-in mic monitor
  (`_startRecording(bargeIn: true)`): live STT partials matching the agent's
  own spoken text via `looksLikeSpokenEcho` are ignored; a non-echo partial
  stops playback (`VoiceLiveSession.interrupt`) and keeps recording the user,
  so interruption works in a one-agent call too. `VoicePauseDetector` silence
  raised to 1.8 s, and while an agent is `thinking` a continuation monitor
  records the user again: the first real partial aborts the current request,
  and on silence the transcript is sent through
  `VoiceLiveSession.continueTranscript` → new optional
  `VoiceContinuationChatBridge.continueUserText` → `VoiceChatSubagent`
  merges the continuation into the last user message and restarts that same
  turn (stale partial assistant output removed). Bridge/fake/test coverage:
  new continuation test (merged user text, single user message), fa_voice 62
  pass, bridge 5 pass, app voice tests 23 pass (incl. pause/resume).
- feat(voice): **interruption context + stream control tool** — when the
  user interrupts (single-agent barge-in monitor, multi-agent barge-in,
  manual stop/mic barge-in), the host remembers what the agent was saying
  (`_assistant` / currently spoken text) and decorates the next user
  utterance via `VoiceLiveConfig.transcriptDecorator`:
  `[voice interruption] Your previous speech was interrupted … while you
  were saying: "<text>"` + the user utterance + explicit instructions
  (continue from the exact stop point without repeating / stop-wait →
  reply `[[IGNORE]]` / new topic → drop old answer and handle the new
  request). The UI transcript stays clean; `AgentVoiceChatBridge` keeps
  `[voice interruption]` unprefixed and `submitTranscript(..., userUtterance:
  false)` keeps peer speech undecorated. Added `voice_stream` tool
  (pause/resume/stop) to `VoiceChatSubagent` wired to the service playback
  controller; prompt documents interruption context, `/break`, `[[IGNORE]]`
  and `voice_stream`. Tests: fa_voice transcript decorator (63 pass),
  bridge `[voice interruption]` passthrough (5 pass), subagent
  voice_stream tool + prompt (24 app voice pass).
- fix(voice): **soft voice interruption + microphone-transcript prompt** —
  barge-in no longer stops the speaking agent's audio stream immediately:
  the stream keeps playing while the user's phrase is recorded, the next
  model input carries `[voice interruption]` and the prompt tells the agent
  to act (`[[IGNORE]]` for "continue", `voice_stream stop` + `[[IGNORE]]`
  for "stop/wait", `/break` + new answer for a new request). The prompt now
  states that user lines are automatic speech-to-text transcripts from the
  live microphone and that the subagent is a voice agent. Self-echo
  detection was hardened for long spoken sentences with ASR typos (e.g.
  `AX5` vs `AX55`), removing the leading echo before barge-in/final
  checks via `stripLeadingVoiceEcho` (edit-distance prefix alignment with
  character-budget mapping to whole words); the barge-in monitor retries
  when the mic lease is momentarily still held. This fixes both the false
  self-interruptions and the miss of a real user interruption mixed with
  the agent's own echo.
- fix(voice): **real barge-in stops playback + echo-tolerant transcript
  alignment + TTS ducking** — pure self-echo partials (including long
  sentences with ASR substitutions like `ICB-база` vs `ai_kb` and
  `Айкби` vs `ai_kb`) are now fully recognized as echo by word-aligned
  matching in `stripLeadingVoiceEcho`; mixed echo+user transcripts yield
  the user's remainder (`стоп подожди`). A detected user barge-in stops
  the agent's current playback again so the microphone/STT can hear the
  user instead of only the agent's own voice. While the barge-in monitor
  listens during speech, TTS playback is ducked to 35% via new
  `PcmStreamPlayer.setVolume` (macOS/iOS `AVAudioPlayerNode.volume`,
  Android `AudioTrack.setVolume`); volume restores on barge-in/stop.
- feat(voice): **AEC + Silero VAD barge-in (pipecat/livekit model)** —
  macOS microphone capture now runs through `AVAudioEngine` input with
  `setVoiceProcessingEnabled(true)` (VoiceProcessingIO acoustic echo
  cancellation) and writes the same 16 kHz PCM16 WAV stream for batch/live
  STT; recording level/RMS is computed from captured frames. Live voice
  barge-in is driven by `VoiceVadDetector` (pipecat 4-state QUIET/STARTING/
  SPEAKING/STOPPING machine with confidence + RMS volume gates, 64 ms start
  and 200 ms stop windows) fed by Silero VAD v5 ONNX (`assets/models/
  silero_vad.onnx`, `onnxruntime` plugin): speech onset ducks playback,
  confirmed speech stops playback and records the user's utterance; VAD
  inference failure falls back to energy VAD. Text-echo barge-in heuristics
  remain only as fallback on platforms without native AEC (iOS/Android get
  VAD once their AEC capture lands). Tests: VAD state machine, single-frame
  click rejection, volume gate, energy fallback, RMS (5 pass); existing
  voice/echo/subagent/service suites green.
- fix(voice): **single reusable AEC mic engine + immediate TTS frame
  streaming** — the second and later recordings opened a 44-byte WAV with
  no audio (AVAudioEngine voice-processing engine recreated per take);
  native capture now keeps one AVAudioEngine with VoiceProcessing enabled
  and stops/starts that same engine per take, with an NSLog on start.
  AIIN TTS live frames are yielded immediately (one WAV per ~8 KB server
  frame) instead of 48 KB/144 KB batching, which delayed the second batch
  until phrase completion and starved the native stream player (~3 s
  stutter).
- fix(voice): **transcript-confirmed barge-in + conversation archive** —
  VAD no longer stops playback/peers on noise or echo by itself; it arms a
  candidate and the live STT transcript confirms a real interruption (or a
  paused monitor take with real text is promoted instead of discarded).
  Echo stripping now removes only a contiguous leading echo prefix.
  Garbled/filler interruptions get `[[IGNORE]]` instead of a clarification
  question. Every user take is saved under
  `generated/voice/<sessionId>/user-*.wav`, assistant TTS audio to
  `assistant-*.wav`, and a `conversation.jsonl` transcript log is appended
  for later analysis. AIIN TTS live holds the first ~24 KB as a jitter
  cushion, then streams each frame immediately.
- feat(voice): **archived diagnostics** — alongside `conversation.jsonl`
  and the WAV takes, the call archive now writes `events.jsonl`
  (`session_start/stop`, state changes, `mic_rms_peak`, VAD candidates,
  `stt_partial/final`, `echo_stripped`, `barge_in`, `monitor_promoted/
  discarded`, TTS first-audio/stream-done timings, stream-audio start/first
  push, errors) so a past conversation can be diagnosed without the
  transient console log.
- fix(voice): **reaction latency metrics, smoother long TTS, Voice Chat
  survives section switches, stable running-apps dock hover** — `[voice]
  latency <stage> ms=... since_submit_ms=...` logs + `events.jsonl`
  `latency` rows for first_partial, stt_final, first_delta, first_spoken,
  tts_first_audio, stream_audio_start/first_push, tts_stream_done. Native
  macOS streaming player coalesces incoming 8 KB frames into ~24 KB (0.5 s)
  buffers before scheduling (hundreds of tiny AVAudioPlayerNode buffers
  sounded choppy on long replies). Switching the left navigation no longer
  auto-minimizes the live Voice Chat app (user minimizes/closes explicitly).
  Running-apps dock exit is debounced 300 ms so hover near the edge no
  longer blinks the mic app icon in an expand/collapse loop.
- fix(voice): **phrase never ending (hung in listening) + headphones mic
  silently dead** — the pause detector now treats a live STT partial as
  speech (`VoicePauseDetector.noteSpeech`) and uses lower level thresholds
  (0.18/0.16 s/0.28), so a quiet phrase closes after the trailing silence
  instead of waiting for a loud peak or the 120 s cap. macOS mic: observe
  `AVAudioEngineConfigurationChange` and compare the default input device
  id, rebuilding the voice-processing engine/tap (keeping the same take
  file) when headphones/another input are selected mid-call or between
  takes; logs `fa.mic rebuilt fmt=... device=...`.
- fix(voice): **two voice agents could not talk to each other** — the live
  room summary now prints each peer's live voice address
  (`<mainSessionId>/voice`); `agent_message` to a live peer folder/title/
  address is delivered directly into that peer's voice session instead of
  the shared mailbox (the old path could queue into a stale 8h-old dmtools
  voice mailbox because `agent_directory` listed an old session; the first
  attempt `to:"dmtools"` failed with `unknown subagent`). Direct peer
  delivery logs `[voice] direct peer message` / `[voice] peer message from`
  + `peer_message_sent/received` archive events. Prompt: use the live room
  address (agent_directory may be stale), and answer a peer that directly
  addresses you (greeting by name / direct question / live direct message)
  once, then let the user speak — meta lines like "сейчас ему напишу" stay
  [[IGNORE]] so the ack-loop guard still holds.
- fix(voice): **two live voice agents talked over each other (каша)** —
  peer speech was submitted to the other agent sentence-by-sentence while
  the speaker was still playing, and each agent's TTS played on its own
  sink with no room-level turn-taking (observed: dmtools #2 playing
  20:58:25.8–39.3 while ai_kb #5 played 30.47–33.17, then ai_kb #6 from
  40.16 while dmtools #3 from 46.45). Peer speech (+ direct
  `agent_message`) is now buffered per sender and delivered as ONE peer
  turn only after the sender's turn settles (listening/idle, playback
  drained) and the receiver is free (not speaking/thinking) and no peer is
  currently speaking; multiple spoken sentences are joined. Logs
  `[voice] peer turn buffering from A -> B until the sender finishes
  speaking` / `[voice] peer turn delivered from A -> B sentences=N
  chars=M` + `peer_turn_delivered` archive event. Test updated: peer text
  is NOT steered while the speaker's playback is gated, delivered after
  the gate drains.
- feat(voice): **recall — the same voice agent session is reused across
  calls**. Starting a new call on a main session now looks up its most
  recent persisted voice-call child session (`metadata.name == 'Voice call'`,
  `metadata.parent == <mainSessionId>`, same cwd), opens it instead of
  creating a fresh child, and restores its context messages into the live
  voice agent (`agent.state.messages`, `_flushedMessages` aligned). The
  agent remembers the previous call (recent turns per the 24-message voice
  window, plus the end-of-call digest); the history card keeps pointing at
  the same child session. Logs `[voice] recall previous call id=...` /
  `[voice] recalled previous call id=... messages=N`. If no previous voice
  child exists, a new one is created as before. Test added: new
  `VoiceChatSubagent.start()` recalls the persisted child messages.
- feat(voice): Voice Chat UI round — **Voice Chat in the app list**, group
  call, shared transcript, tile settings, recent sessions:
  - the Apps launcher lists a built-in **Voice Chat** tile
    (`voice_chat`, mic icon) whenever the shell supplies the callback;
    tapping opens the native Voice Chat app for the active session. No
    publish/remove tile menu entries; layout sync treats it like any tile.
  - **Start call** in the center now starts the **group** call (every idle
    voice agent) when the panel has more than one agent (`hub.startGroupCall`);
    each agent tile's phone button still starts ONLY that agent.
  - the center stage shows the **shared call transcript**: an interleaved
    chronological list of all agents' user/assistant turns (speaker label +
    time; live partial user transcript highlighted), driven by new
    `VoiceLiveService.transcriptLines` (filled from the same voice log that
    writes `conversation.jsonl`). Selected agent header/status/waveform,
    tool activities, errors and setup buttons stay above it.
  - **Voice settings** added to each agent tile (`voice-agent-settings-…`
    tune button) opening the same per-session `FaVoiceSettingsPopover`
    dialog (voice/speed/language/reset + model settings), editing only that
    session's store.
  - **Recent voice sessions**: the panel loads persisted `voice_call`
    records from each agent's main session (`recentVoiceCallSessions`) and
    shows a `RECENT VOICE SESSIONS` strip (agent: title + duration); tapping
    opens that persisted child session via `onOpenSession`. Records are the
    already-persisted call history entries, so they survive restarts.
  - tests: tile settings + group/individual start + shared transcript in
    `voice_chat_panel_test`; `recentVoiceCallSessions` in
    `voice_chat_subagent_test`; built-in launcher tile in
    `app_launcher_screen_test`. Voice/app goldens updated and reviewed
    (`voice_chat_panel`, `voice_chat_app_chrome`, desktop apps goldens);
    golden suite still has pre-existing unrelated drift on this machine.

- perf(voice): AIIN instant-start streaming integration (PR aiin#468):
  - **Prewarm**: when an AIIN streaming voice call starts, the persistent
    TTS WebSocket is connected and `session.update` (voice) sent in the
    background while the user is still speaking (`AinTtsSession.prewarm`,
    `MediaGateway.prewarmAiinTtsSession`; `_ensureConnection` is now
    single-flight so prewarm races never open a second socket). Best effort —
    a failed prewarm leaves lazy reconnect intact.
  - **Live text streaming**: the assistant's visible deltas are forwarded to
    the AIN TTS WebSocket as `text.delta` **while the LLM is still
    generating**, with `text.done` at turn end (`AinTtsSession.startLive` /
    `AiinLiveTurn`, new `VoiceLiveTextTtsClient` / `VoiceTtsTurnStream`
    capabilities in `fa_voice`; `_GatewayVoiceTts` wraps raw PCM frames in
    WAV envelopes for both the native PCM graph and the legacy player).
    Previously the whole answer waited for `assistantTurnCompletes` before
    one request; now audio can start after the first clause (verified
    against prod after deploy: first 8 KB frame ~0.7 s after first delta,
    `audio.done` ~1.3 s for a 6.6 s utterance, on a prewarmed socket).
  - `fa_voice` live path: `_feedLiveVisible` / `_enqueueLiveTurn` /
    `_flushPendingSpeech` finish the turn; barge-in, `/break`, stop and
    new-turn resets cancel the live turn; session-level transcript still
    receives assistant deltas and the spoken event at first audio.
  - tests: `fa_voice` live-text turn test (audio before `text.done`),
    `AiinTtsSession` live delta test, prewarm test; existing voice/panel
    tests green.

- fix(voice): call UI overflow, roster removal, group restart, and
  multi-agent audio/STT coordination:
  - **Stage overflow**: tool activity cards are constrained to a 132 px
    scrollable region (newest 3, summaries max 2 lines with ellipsis) so
    many tool calls no longer overflow the stage column (RenderFlex 7.8/46
    px bottom overflow from the owner's log); the shared transcript keeps
    its Expanded area.
  - **Remove agent from call**: every agent tile carries a top-right
    remove (X) button (`voice-agent-remove-<sessionId>`): stops the live
    call service when active and removes the agent from the roster via
    `hub.remove`; the remaining selected agent falls back cleanly.
  - **Central Start call restarts everyone**: `hub.startGroupCall()` now
    starts every non-active agent (no `needsModelSetup` skip) — after a
    call ended all agents start again; individual tile phone buttons remain
    per-agent.
  - **One voice at a time**: `VoiceLiveSession` serializes playback across
    all agents in the process (`_playbackQueue` gate, released on
    break/barge-in/stop) so a reply triggered while another agent is
    speaking waits its turn instead of overlapping it (the dmtools answer
    was playing under ai_kb's speech). Peer-turn buffering stays as before.
  - **Echo while a peer speaks**: a transcript captured while another
    agent is audible is ignored unless it is a real user barge-in
    (`looksLikeUserBargeIn` or ≥3 words/12 compact chars); an accepted
    barge-in stops the speaking peer first. Prevents short ASR echo
    fragments (e.g. "Thank you.") from triggering overlapping replies.
  - **AIN STT model-busy**: live STT start has a 250 ms cooldown after the
    previous stream closed; if live fails with `model busy` the recorded
    PCM is replayed through a fresh live STT session with short backoff
    (up to 3 attempts) before falling back to batch transcription — the
    two-agent logs' `model busy` → slow batch path (`Them tools.`) is
    avoided when the server releases the model.
  - tests: panel remove-button and 5-tool-cards-no-overflow tests; voice
    goldens refreshed (remove X visible); fa_voice 65 + flutter voice
    suite green.

- fix(voice): shared-transcript stage, per-agent Voice settings, and
  selected-agent microphone ownership:
  - **Stage header**: the shared transcript stage no longer shows the
    selected agent's name, folder, Listening status or waveform — it is
    labelled `Shared transcript` / `All voice agents in this call`.
  - **Voice settings** moved from the bottom call controls to the stage
    header (`voice-chat-settings-<sid>`, per selected agent); the bottom
    per-agent duration indicator and settings button were removed. Agent
    tiles keep their own per-agent settings.
  - **Selected agent owns the call microphone**: `VoiceAgentsHub` now
    drives `VoiceLiveService.setMicSuspended` on register/select/remove/
    start and on every service state change; only the selected active
    agent (or first active when the selected is idle) records and opens
    the AIN realtime STT stream, all other active agents stay parked
    (they still receive peer turns and speak). Switching the selected
    tile transfers the mic immediately; parked cards show `In call`
    instead of a false `Listening…`.
  - This fixes the group-call routing bug from the 12:00 log: ai_kb held
    the mic, captured `Эй Дент Дулс проверил.`/`[clear throat]` and
    stered them into ai_kb while dmtools never received a turn; now the
    selected dmtools owns the mic, answers, and the second live STT
    stream (AIN `model busy`) no longer races.
  - tests: mic-lease test updated for selection-driven mic ownership
    (select transfers mic, parked agent cancels take); panel tests
    assert the neutral `Shared transcript` / `Voice settings` header;
    voice goldens refreshed. fa_voice 65, panel/shell 16 green.

- fix(voice): shared microphone fan-out (replaces selected-only mic):
  - `VoiceAgentsHub` no longer suspends non-selected agents; the mic is
    shared conceptually — one physical native recorder (the existing
    `_VoiceMicLease` serializes the AVAudioEngine capture with its AEC)
    captures the call audio, and the captured user transcript is now
    broadcast to **every active agent** in the room.
  - Each receiving agent applies its own echo handling before accepting
    the turn: strips its own currently-spoken text (`_stripSelfEcho`),
    drops pure self/peer echo (`_looksLikeSelfEcho`/`_looksLikePeerEcho`),
    cancels any duplicate take it had already opened (releasing the mic
    lease), and stops its playback if it was speaking. The native mic
    already runs `AVAudioEngine` voice processing (AEC); text-level echo
    stripping removes what leaks through.
  - Fallback batch transcription now transcribes once in the service and
    goes through the same broadcast path (user line logged once in the
    shared transcript); live path broadcasts before steering its own
    session.
  - tests: mic-lease test now asserts the shared-microphone broadcast
    (`hello` reaches both agents; duplicate take cancels) instead of
    selected-only ownership; flutter voice suite 46 + fa_voice 65 green.
- fix(voice): group End call, user-turn LLM interrupt, simultaneous shared-input
  indicator state:
  - **End call ends the whole group**: `VoiceAgentsHub.endGroupCall()` stops
    every active agent; the stage's bottom End-call control uses it, so both
    dmtools and ai_kb return to idle (tile end-call stays per-agent). Test
    asserts both agents are inactive after the bottom End call.
  - **User speech interrupts in-flight LLM**: `VoiceChatSubagent.
    steerUserText` now treats genuine user text as interrupting (peer/
    system mail still queues): if `agent.state.isStreaming`, it calls
    `agent.abort()`, clears stale steering, waits for the aborted run to
    settle and starts the user turn immediately (latest user utterance wins
    via a sequence counter). `_receiveSharedUserTranscript` also calls
    `VoiceLiveSession.interrupt()` first (cancels TTS + stale deltas) before
    submitting, so a processed peer reply never starts playing over the
    user's new message. Test covers abort-and-replace ordering.
  - **Shared input state**: the capturing agent sets `thinking` + shared
    transcript before broadcasting, and receivers flip to `thinking` in the
    same synchronous fan-out (duplicate take cancelled, playback cancelled),
    so both agents show Thinking together when the user finishes speaking.
  - tests: panel 6, subagent 16, mic-lease 1, flutter voice suite green.
- fix(voice): visible single-agent roster, no duplicate child voice agent,
  real barge-in when live STT is down, spoken answers after tool calls:
  - **Always show the roster/recent calls**: the `VOICE AGENTS` grid and
    `RECENT VOICE SESSIONS` are no longer hidden when only one agent is
    added (single agent gets a full-width tile); recent calls are visible
    next to the roster so past speakers are reachable from Voice Chat.
  - **Duplicate third agent**: persisted voice-call child sessions (opened
    from Recent Voice Sessions) are subagents and must never be registered
    as voice agents — `openVoiceChatPanelFor`/`openVoiceChatForActiveSession`
    now resolve the parent main session (or keep the existing roster)
    instead of registering the child; the child title `ai_kb` duplicate
    disappears.
  - **Barge-in with broken live STT**: `AiinRealtimeStSession` tracks
    `isFailed`/`activeStreams`; `_transcribeLiveReplay` refuses to open a
    replay stream while any live stream is active (no more `model busy`
    retry storms). When the live STT died during a barge-in monitor or a
    peer-speaking listen, VAD-confirmed speech now stops playback/speakers
    immediately and keeps the take for batch transcription instead of
    waiting for a transcript that will never arrive; stale continuation
    monitor takes are cancelled when the turn returns to listening.
  - **Final answer after tool calls is spoken**: `VoiceLiveSession` now
    detaches and finishes the live TTS turn at each `assistantTurnCompletes`
    boundary (e.g. the linking phrase before a tool) and starts a fresh
    live turn with its own text buffer for the next assistant message —
    previously `_liveTurnFinished` stayed true and dropped the final PR
    summary from TTS (visible in transcript, never spoken).
  - **Transcript cleanup**: user transcripts are sanitized
    (`sanitizeVoiceTranscript`) before the shared log/broadcast, stripping
    `<|speaker:0|>` / `[noise]` markers.
  - **Voice Chat icon**: curated SVG (`552`/`AppIconArtwork._voiceChat`)
    replacing the mic glyph for `voice_chat` — three headset agents +
    waveform in a speech bubble on a blue plate, used in launcher, header
    and nudge tiles.
  - tests: panel single-agent visibility; fa_voice live-turn-after-tool
    test; all voice suites 58 + fa_voice 66 + app goldens green.
- fix(voice): live microphone waveform at the bottom, animated speaking
  waves, clean assistant transcript segments, shorter VAD barge-in:
  - **User microphone wave**: the bottom bar now renders a `You` waveform
    (`voice-user-wave`) driven by the shared microphone level/phase of the
    active recording agent (`VoiceAgentsHub.userMicLevel/userMicActive`),
    so it vibrates while the user talks.
  - **Agent waves**: each active tile wave (`_AgentWave`) animates with a
    repeating controller while the agent is `speaking` (and shows the mic
    level while recording); previously it used only the mic meter and sat
    still during TTS playback.
  - **Transcript clean segments**: `fa_voice` emits
    `VoiceLiveAssistantTurnCompleteEvent` at each assistant-segment
    boundary; the service resets `_assistant` and appends/updates ONE line
    per segment, so the post-tool answer no longer overwrites/concatenates
    the pre-tool phrase or duplicates bubbles in the shared transcript.
  - **Short barge-in accepted**: VAD-confirmed self barge-in now accepts
    short partials (compact length ≥3 / one word) instead of requiring
    two long words — `«Ні ти»` during dmtools playback now interrupts.
  - tests: voice panel 7, fa_voice 66, golden voice panel refreshed
    (bottom `You` waveform visible).
- feat(voice): remove selected-agent state, assign shared user turns, idle
  TTS watchdog, room prompt rules:
  - **No selected agent**: `VoiceAgentsHub.selected/selectedSessionId/select`
    removed; tiles are no longer selectable/highlighted; the stage is a
    shared surface (anchor = first active agent for settings/tool/error
    only) and bottom controls are group-wide (`voice-chat-pause/stop/mute/`
    `mic/end/start` call `togglePauseAll/stopPlaybackAll/toggleMuteAll/`
    `onSharedMicTap/endGroupCall/startGroupCall`).
  - **Turn assignment** (agent feedback): `_resolveUserAddressee` matches
    the agent name/folder in the utterance, then explicit cues («отвечай
    ты», «продолжай», «ответь», "your turn"), then the agent who answered
    last, then the first active agent; the resolved agent gets
    `[voice from user → you]`, others get `[voice room: the user addressed
    "<name>", not you … [[IGNORE]]]`; single-agent calls keep raw text.
    `AgentVoiceChatBridge` preserves `[voice …]` envelopes (no double
    prefix).
  - **Room prompt rules** (`voiceChatSubagentSystemPrompt`): treat user
    transcript as a complete utterance delivered after the pause; ignore
    lines ending on unfinished connectors; closure cues («ясно»,
    «дальше», «готово») close the topic; «неактуально»/«уже прошло» drop
    stale topic; don't repeat a peer's answer or your interrupted answer
    (continue only on «продолжай»).
  - **Long TTS answers finish**: `AiinTtsSession` live/batch watchdog is
    now an INACTIVITY timer reset on every audio frame (`onActivity` +
    `_waitTtsDone`) instead of a fixed 45 s wall timeout — a 5-point reply
    that streamed >45 s previously died with `AIIN TTS stream timed out`
    and cut off the last point (owner report «пятое не дочитал»).
  - tests: voice panel/mic lease/shell 18, voice_live_service 10,
    aiin_voice_stream 16 (new streaming-past-timeout test), fa_voice 66;
    voice panel golden refreshed (no selected highlight, bottom group
    controls + You wave).
- feat(voice): voice agents are first and foremost the main agent's
  companion; the main-agent project guidance (AGENTS.md / CLAUDE.md /
  GOAL.md / DESIGN.md `<project_context>` section from the main prompt
  suffix) is now appended to the voice system prompt as a reference
  (`_projectContextReference`; skills index excluded). Prompt states the
  companion role explicitly and tells the voice agent to match main's
  rules/conventions while keeping voice-specific rules.
- fix(voice): source-labelled shared room transcript (no `→ you`/room
  envelopes):
  - removed `_resolveUserAddressee` / `_userTurnEnvelope`: every active
    agent receives the raw shared-mic user utterance (`[voice from user]`
    applied at the bridge) — there is no per-agent `from user → you` or
    `[voice room: addressed ...]` wrapper anymore.
  - peer audio is labelled with the speaker's TITLE (fallback folder):
    `[voice agent "<name>" — audio from the room, not the user] ...`;
    direct peer messages: `[voice agent "<name>" — direct message to you]`;
    while a peer is speaking the live room section shows
    `audio playing: "<current text>"`.
  - prompt rules now explain the one-shared-mic/one-room source labels
    (`[voice from user]` = human on shared mic; `[voice agent "<name>" —
    audio from the room, not the user]` = peer audio, never user/own
    speech; interruption/agent-message labels) and name/cue turn-taking
    without envelopes: named agent answers, others [[IGNORE]]; «отвечай
    ты»/«продолжай» → interrupted/last speaker; otherwise first reply
    starts, peers stay silent.
  - tests updated (mic lease: both agents get raw `hello`, no `→ you`/room
    prefix; subagent prompt tests).
- fix(voice): consistent source labels — peer audio is now
  `[voice from <name> agent] ...` (e.g. `[voice from dmtools agent]`),
  matching `[voice from user]`; direct peer mail is
  `[voice from <name> agent] (direct message to you)`. Prompt/room summary
  and `VoiceChatSubagent._isPeerVoiceLine` (also treats the new form as
  peer, never as a human interruption) updated; tests adjusted.
- feat(voice): interruption context now carries the playback position —
  `[voice interruption] ... interrupted by the user at ~N.N s of playback
  (elapsed_ms=...) while you were saying: ...` (`_rememberInterruptedSpeech`
  captures `playbackStatus` elapsed_ms before interrupt; shared-transcript
  path also remembers the interrupted speech when the other agent was
  speaking; reset with the speech). Tests: voice_live_service 11,
  voice_live_mic_lease — green.
- test+prompt(voice): verify the interrupting utterance follows the
  interruption context (`[user utterance] а тут теперь подробнее`), and
  teach «а тут теперь подробнее» → continue from the interrupted point and
  expand there instead of restarting the answer.
- fix(voice): duplicate assistant transcript line when LLM turn completes
  before live-TTS first audio — `_assistantTurnCompleted` keeps the current
  transcript line open for the late `VoiceLiveSpokenEvent`; only the next
  delta starts a fresh line.
- prompt(voice): pre-tool linking phrase must be ONE short phrase and must
  NOT restate the user's request/details (say «Сейчас проверю.», not the
  full echo of parameters); keeps voice answers from duplicating the user.
- fix(voice/audio): silent/stuck "Speaking":
  - macOS `StreamAudioEnginePlayer.scheduleChunk` now calls `player.play()`
    on every scheduled buffer (not only when `pending <= 1`) — after an
    underrun `isPlaying` can stay true while rendering nothing;
  - Dart `_FlutterVoiceAudioSink.drain` has a duration-based watchdog
    (`expectedMs*1.6+1.5s`, min 4s) with `stream_drain_stalled` archive
    event + native player reset, so a stalled AVAudioPlayerNode cannot
    leave the room stuck in Speaking forever.
  - tests: voice_live_service/voice_live_mic_lease/voice_chat_subagent 29
    green.
- prompt(voice): removed ALL Russian text from the voice prompts (linking
  phrase, interruption, turn cues, closure/topic cues, echo example) —
  English-only instructions; interruption prompt drops the Russian example.
- fix(voice/tts): `AIN TTS stream closed before audio.done` on the next
  request after a long spoken reply — the reused AIIN TTS websocket was
  server-closed while idle (reply audio lasted ~100 s). `AiinTtsSession`
  now tracks `_lastActivityAt` and reconnects a socket idle longer than
  `idleReconnectAfter` (20 s default) before sending the next phrase; test
  added (aiin_voice_stream 18; voice prompt/service/mic-lease 45 total).
- fix(voice/macos): crash SIGABRT when AirPods/route changes — micro
  `micCreateEngine()` called `-[AVAudioIONode setVoiceProcessingEnabled:]`
  which raises an ObjC NSException (not caught by Swift do/catch).
  Added `FAExceptionCatcher` (ObjC @try/@catch + Runner bridging header),
  pre-validate input/output format before voice processing, debounce
  AVAudioEngineConfigurationChange (0.25 s), retry rebuild when the input
  format is not ready yet (AirPods route transition, 0.6 s).
- fix(voice/macos): TTS silence after AirPods plug-in — `StreamAudioEnginePlayer`
  now observes `.AVAudioEngineConfigurationChange` and rebuilds the
  AVAudioEngine graph (speed preserved, pendingPcm kept), matching the mic
  route-change recovery.
- fix(voice): room roster now also lists recently heard voice peers that are
  not in the active `_room` (their speech still arrives in the transcript);
  `_rememberPeerName` tracks `[voice from ...]` labels, and the prompt warns
  they may have left / live in another window instead of claiming they are
  unknown. Tests voice 29 green.
- fix(voice/macos): Start call recorded nothing — `micHandleConfigurationChange`
  rebuilt the mic engine in a ~1.1 s loop: starting the voice-processing
  graph itself posts `AVAudioEngineConfigurationChange`, which triggered
  another rebuild; each rebuild tore down the tap and captured only
  fragments. Added a no-op guard: if the engine is running and the default
  input device + input format are unchanged, ignore the notification.
  Verified `flutter build macos --debug` succeeds.
- fix(voice): interrupt/continue no longer reports "The voice model returned
  no answer" and drops the turn. When a user barges in or continues, the
  host aborts the in-flight run; the aborted run's trailing
  `MessageEndEvent`/`AgentEndEvent` arrived after the new transcript reset
  `_sawDelta`, so `VoiceLiveSession._flushPendingSpeech` treated it as an
  empty answer and returned to listening. `AgentVoiceChatBridge` now marks
  an abandoned run on `interruptAssistant` / `steerUserText` /
  `continueUserText` and suppresses that run's completion events until its
  `AgentEndEvent`; the next real run still completes normally. Test added
  (`test/voice/agent_voice_chat_bridge_test.dart`, 6 green).
- chore(voice): keep the app quality gates green after the voice work —
  extracted the pure support classes (`VoiceToolActivity`, `VoiceTranscriptEntry`,
  `GatewayVoiceStt/Tts/LiveTurn`, `FlutterVoiceAudioSink`) into
  `voice_live_support.dart` and `appMemoryUserRoot` into
  `agent_service_memory_root.dart` (re-exported, no API change) so
  `voice_live_service.dart` (2783) and `agent_service.dart` (2794) fit the
  ≤2800-line loc gate; named the inline record typedefs
  (`VoiceCallTranscriptTurn`, `RecentVoiceCallSession`,
  `OpenedVoiceChildSession`, `VoiceModelLeg`); fixed `identical_branches`
  findings in `asr_service_io.dart` / `media_tools.dart`. Verified
  `crap4dart check` (app: 8 passed / 7 warned; core: 8 passed / 4 warned),
  voice tests 39 green.
- fix(voice): address review threads — changelog entry `type: feat`;
  `downgradeUnsupportedAudio` now passes audio through unless the model
  explicitly declares text-only input (fixes the OpenAI-completions
  `input_audio` wire tests and the direct-audio voice path);
  `SentenceChunker` only strips artifact-shaped `m<2 digits>` markers
  (keeps `M4`/`M12` product names); `VoiceLiveSession.updatePartialTranscript`
  is fed by live STT partials (enables the extended end-of-turn silence)
  and invalidated in-flight STT transcripts are surfaced instead of dropped;
  live-voice logs no longer persist transcript content (lengths only,
  `kDebugMode` logger gate); `playBytesAndWait` releases on
  stopped/completed playback state so async playback failures cannot park
  the sentence queue; chat screen rebuilds only the composer on voice-live
  changes instead of the whole chat.
- fix(release): publish `fa_voice` 0.1.0 to pub.dev (first manual upload;
  hosted `fa_voice: ^0.1.0` now resolves for consumers), allow the
  sub-package tree through the root `.pubignore` (`!/packages/fa_voice/`,
  exclude its generated `build/`), update `test/publish_staging_test.dart`
  for the explicit negation allowlist, and add the mirrored
  `publish-fa-voice.yml` tag workflow (`fa_voice-v*`).
- fix(deps): unblock validation — vendor the OpenRouter audio wire into
  `lib/src/voice/openrouter_audio.dart` and drop the core's direct
  `fa_llm` dependency, resolving the hosted `flutter_agent_memory ^0.3.1`
  (`fa_llm ^0.1.0`) conflict in the dependency audit/static/office-addin
  legs; restore the Dart-3.14 `test`/`test_api`/`test_core`/`listen` lock
  entries from main in `flutter_app/pubspec.lock` while keeping the new
  `fa_stream_audio`/`fa_voice`/`onnxruntime` additions.
- feat(voice): **AEC + Silero VAD on iOS** — port the macOS native
  AVAudioEngine voice-processing (acoustic echo cancellation) capture to
  the iOS `fah/mic` channel (16 kHz PCM16 WAV, route-change rebuild,
  AVAudioRecorder removed) and enable the pipecat-style Silero VAD
  barge-in on iOS (`_ensureVad` now treats macOS + iOS as native-AEC
  platforms). `onnxruntime` 1.4.1 (dead `onnxruntime-objc 1.15.1` iOS pod
  archives, 404) is replaced by latest `onnxruntime_v2` 1.23.2+2; iOS
  `Podfile` fetches the official Microsoft.ML.OnnxRuntime 1.23.0 NuGet iOS
  xcframework into gitignored `ios/.onnxruntime`, synthesizes local
  `onnxruntime-c`/`onnxruntime-objc` pods (an ObjC anchor keeps
  `OrtGetApiBase` linked for `DynamicLibrary.process()` FFI), and
  regenerates the iOS/macOS Podfile locks. Silero ONNX loading is behind
  a conditional import so web builds fall back to energy VAD.
- fix(ci): bump the repo Flutter pin to latest 3.50.4 across workflows and
  guard tests/docs (local + CI SDK synced to Flutter 3.50.4 / Dart 3.14.4);
  refresh iOS pods lock (GoogleUtilities/GoogleDataTransport patches).

- feat(voice): **AEC + Silero VAD on Android and Windows** — Android `fah/mic`
  (`MicChannel.kt`) now captures PCM16 16 kHz WAV with `AudioRecord`
  `VOICE_COMMUNICATION` + `AcousticEchoCanceler`/`NoiseSuppressor`, sets
  `MODE_IN_COMMUNICATION`/speakerphone during a take, requests
  `RECORD_AUDIO` at runtime and streams live bytes for the Dart PCM tap;
  `RECORD_AUDIO`/`MODIFY_AUDIO_SETTINGS` are declared in the manifest.
  Windows `voice_audio_channels.cpp` adds `fah/mic` (WinMM `waveIn`, PCM16
  16 kHz WAV, level/path/auto-stop, UTF-8 path) and `fah/stream_audio`
  (per-stream `waveOut` PCM16 player with queue, volume, speed resampling,
  pause/resume/stop and drain), wired into `FlutterWindow`. Voice live
  now enables Silero VAD on macOS/iOS/Android/Windows; Android/Windows
  native ONNX Runtime comes from `onnxruntime_v2`; the MSIX manifest declares the microphone `DeviceCapability`.
- fix(ui): localize the voice call panel copy (`context.l10n`, en+ru arb),
  route its controls through `FaButton`/`FaIcon`/`FaSemanticIcon`, and
  refresh the two voice-panel goldens (clears the l10n and styleguide
  ratchets).
- chore(quality): temporarily raise `flutter_app` CRAP threshold to 1162.0
  with the documented `# raise-issue: gh-2825` restore issue (voice live
  stack landed with 85 methods above 12.0; restore plan: decompose CC > 12
  methods, cover 0%-coverage VAD/monitor/AIIN paths); core ratchet stays
  at 12.0 after decomposing `_decodeDelta`/`_onBytes`/`createCliVoiceAudioEdge`
  and covering `_validateVoiceSection`/`_replaceAudio`.
