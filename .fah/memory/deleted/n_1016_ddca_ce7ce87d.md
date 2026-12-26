---
id: n_1016_ddca
fingerprint: ce7ce87d91872a0d74fb8563561eca3d56620d39c8836fab8470cf8b0d589107
type: note
deletedRev: 32
---

gh-1947 root cause (fix 5941833): ShellJobRegistry.start registered the job's settle continuation in the CALLING bash call's zone — a background job started ...
