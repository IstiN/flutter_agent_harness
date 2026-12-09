---
type: feat
scope: network
issue: 2724
---

- feat(network): DM agent rows from `GET /api/inbox` now carry `unreadCount`
  and `dmChannelId` through the inbox projection; Chat entries keep the thread
  id (`ChatListEntry.dmChannelId`).
- feat(network): opening a DM agent in Chats (or from a device session/agent
  row in Devices) sends `PATCH /api/channels/dm:…/read` with the last seen
  `envelopeId` (or `{"all": true}` without history) and clears the row badge
  immediately. The server cursor is authoritative: the next inbox read
  recomputes `unreadCount`; no local counter is kept.
- feat(network): Devices session and agent rows render the server-computed
  unread badge (live and local rows included); channel behaviour is unchanged.
