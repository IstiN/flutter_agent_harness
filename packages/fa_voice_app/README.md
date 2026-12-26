# fa_voice_app

Flutter host adapter for the voice2voice live stack: AIIN realtime STT/TTS
streams, gateway STT/TTS clients, Silero VAD, the voice subagent, and the
live voice service. The host-agnostic CLI/SDK seam lives in the root
`flutter_agent_harness` package (`VoiceAgentMode`); this package keeps the
Flutter-app-specific adapters out of the app's CRAP-gated `lib/`.
