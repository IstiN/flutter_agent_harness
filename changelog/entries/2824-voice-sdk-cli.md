---
type: feat
scope: voice
issue: 2824
---

- feat(voice): any active agent can enter voice mode through the shared
  `VoiceAgentMode` controller; the CLI `/voice` toggles with `/voice on`,
  `/voice off`, bare `/voice` switch (and `/voice stop` alias), loads the
  voice-agent prompt plus `VOICE.md` into the agent prompt, and refreshes it
  before every turn so the voice agent can persist standing rules in
  `VOICE.md` (project root or `~/.fah/VOICE.md`).
- feat(voice): `VOICE.md` is auto-included in the project context and the
  voice-agent prompt now lives in `prompts/voice/agent_system.md`.
- refactor(voice): the Flutter live voice stack lives in the `fa_voice_app`
  package; the app keeps thin host adapters, and the app CRAP threshold is
  restored to 12.0 (resolving gh-2825) after moving the big live methods out
  of `flutter_app/lib` and decomposing the residual panel/inbox/media
  methods.
