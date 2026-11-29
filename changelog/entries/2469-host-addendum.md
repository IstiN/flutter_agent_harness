---
type: feat
scope: host
issue: 2391
---

- feat(host): branded products now apply their configured agent name to the
  system prompt, typing indicator, skills copy, and chat avatar; host-only
  products hide the Channels surfaces, and signed-out onboarding presents a
  host sign-in action instead of the stock provider catalog.
- feat(host): web search and page fetching can run through the branded host's
  authenticated gateway with stock markdown rendering, while cube network
  policy is enforced before any host fetch relay.
- fix(host): switching models in a host session now saves the selected model
  mapping through the OpenAI-completions contract instead of throwing.
