---
id: n_0454_c82b_caa4a08b
fingerprint: caa4a08bb209bc2a4da76dfa954d9f2b04338c1bfc7a2807b7960870d3e66dc0
type: note
deletedRev: 75
---

Until ExecutionEnvKbStorage implements KbAppendCapable.appendFile, run memory_delete sequentially because the fallback read+write backend races on parallel d...
