---
type: feat
scope: chat
issue: 2744
---

- feat(chat): the selected avatar in every identity strip (Devices,
  Networks, Local folders) now wears an **accent frame around the avatar**
  instead of a separate vertical capsule/bar; the frame keeps a fixed
  54×54 outer box so selection never shifts the avatar. Local-folder
  session rows now expose the same vertical **⋮** actions menu as the
  chat list — always visible on compact hosts and on hover/focus on
  desktop — wired to the existing Rename/Delete session actions with the
  deletion confirmation. Device and chat overflow icons are vertical too.
  Goldens regenerated and reviewed.
