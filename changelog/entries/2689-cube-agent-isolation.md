---
type: feat
scope: cli
---

- feat(cli): cubes now isolate agents for A/B runs — the session store
  (`~/.fah/sessions`) is unreachable and `<cwd>/.fah/cubes` plus the loaded
  manifest are read-only inside any cube, whatever the manifest grants
  (fs tools, the policy engine and the macOS/Linux kernel profiles).
- feat(cli): new `spec.agentTools` allow/deny narrows the agent's tool set
  while a cube is active; the L1/L2/L3 presets ship level surfaces (L1 local
  tools + `session_search`, L2 adds web and subagents, L3 everything).
