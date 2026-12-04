---
id: n_0543_b9e1_1efee8d7
fingerprint: 1efee8d7c2802b1cb171767e1f304490de954dfb756810ea1b155e739f512874
type: note
deletedRev: 98
---

CPU-шторм fa: корень — overflow в HubClient.defaultBackoff (`1 << (attempt-1)` даёт ноль с attempt 65+), вызывая вечный tight-loop реконнектов к несуществующ...
