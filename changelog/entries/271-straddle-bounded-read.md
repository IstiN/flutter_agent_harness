---
type: fix
scope: cli
issue: 271
---

- fix(cli): session listing no longer permanently skips valid sessions whose
  first JSONL record straddles the 64KB bounded-read boundary (gh-271). A
  multi-byte UTF-8 sequence cut by the chunk boundary used to fail the
  header read (`FormatException: Unfinished UTF-8 octet sequence (at offset
  65536)`), logging `session_list_skip` on every boot and keeping the
  session invisible in the session list and search forever. The header read
  now decodes only the complete needed lines, so affected sessions re-enter
  the listing automatically on the next boot.
