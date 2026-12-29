---
type: feat
scope: voice
---

- feat(voice): Fa sends stress_mode=mix to AIIN BlueTTS on the streaming
  WebSocket session.update and on HTTP /audio/speech requests to aiin.by,
  so explicit + stress marks are honoured while unmarked homographs stay
  automatic.
- prompt(voice): the voice prompt tells the agent to put + before the
  stressed vowel in ambiguous Russian homographs (зам+ок / з+амок,
  мук+а / м+ука) and unusual names such as Дж+онатан.
