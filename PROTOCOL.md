# romacs-jabber Service Protocol

`romacs-jabber` follows Romacs's `CONTRACT.md` out-of-process service boundary:
the Elixir/BEAM daemon owns XMPP transport, TLS, SASL, XML parsing, Stream
Management, MAM archive sync, HTTP uploads, link previews, and the SQLite+FTS5
store.  Romacs Lisp owns commands, policy, keymaps, worker-VM formatting, and
native UI surfaces (`romacs-list-mode`, `romacs-input-session`, `keymap-popup`).

The BEAM is never loaded in-process via libffi (`CONTRACT.md`: "A language
runtime (GHC's RTS, the BEAM, a Python interpreter) is never loaded in
process").

## Transport & Discovery

- **Socket:** private `AF_UNIX` stream socket at
  `$XDG_RUNTIME_DIR/romacs/services/jabber.sock` (directory mode `0700`, socket
  mode `0600`).  Configurable via `ROMACS_JABBER_SOCKET` for isolated tests.
- **Database:** SQLite in WAL mode with FTS5 at
  `$XDG_DATA_HOME/romacs-jabber/jabber.db` (default
  `~/.local/share/romacs-jabber/jabber.db`, configurable via
  `ROMACS_JABBER_DB`).  The daemon is the sole writer.
- **Lifecycle:** daemon may outlive Romacs restarts.  Lisp connects to a live
  socket if present, or starts `romacs-jabber-daemon` detached and retries
  asynchronously without blocking the main VM.
- **Discovery order in Lisp:** live socket → `romacs-jabber-program` option →
  repo `bin/romacs-jabber-daemon` → `PATH` → XDG data dirs.

## Framing

NDJSON (one UTF-8 JSON object per newline, JSON-RPC 2.0 shapes), matching
`romacs-agent-rpc.el` and `romacs-mail`:

- **Max line length:** `1048576` bytes (1 MiB).  Larger frames are rejected as a
  protocol error.
- **Hello (first line sent by daemon on accept):**
  ```json
  {"hello":"romacs-jabber","version":[1,0],"capabilities":[...],"max_line":1048576,"db":"/path/to/jabber.db","epoch":"..."}
  ```
- **Request:** `{"jsonrpc":"2.0","id":N,"method":"...","params":{...}}`
- **Reply:** `{"jsonrpc":"2.0","id":N,"result":...}` or
  `{"jsonrpc":"2.0","id":N,"error":{"code":C,"message":S,"data":{"kind":K}}}`
  Bad requests always receive an error reply and never close the socket.
- **Event (daemon → client):** `{"jsonrpc":"2.0","method":"...","params":{...}}`
  (no `id`).

## Methods

### Accounts & Presence
- `accounts.configure` `{accounts: [{jid, password?, resource?, server?, port?, connection_type?, auto_connect?}]}` → `{accounts: [...]}`
  Passwords live in BEAM memory only and are never written to SQLite or logs.
- `accounts.connect` `{account?}` → `{connecting: [...]}`
- `accounts.disconnect` `{account?}` → `{disconnected: [...]}`
- `accounts.status` `{}` → `{accounts: [{account, state, full_jid, show, status, sm_enabled, sm_resumed, mam_syncing, error?}]}`
- `presence.set` `{account?, show, status?, priority?}` → `{ok: true}`
- `csi.set` `{account?, state: "active"|"inactive"}` → `{ok: true}`

### Roster & Conversations
- `roster.list` `{account?}` → `{accounts: [...], contacts: [...], rooms: [...], bookmarks: [...], pending_subscriptions: [...]}`
- `roster.add` `{account, jid, name?, groups?}` → `{ok: true}`
- `roster.remove` `{account, jid}` → `{ok: true}`
- `roster.rename` `{account, jid, name, groups?}` → `{ok: true}`
- `roster.subscription` `{account, jid, action: "subscribe"|"subscribed"|"unsubscribe"|"unsubscribed"}` → `{ok: true}`
- `conversations.list` `{account?}` → `{conversations: [{account, peer, type, name, show, status, unread, mentions, last_body, last_timestamp, last_sender, typing, joined?, subject?, participant_count?}]}`

### Messages & Archive
- `messages.list` `{account, peer, before_id?, limit?}` → `{messages: [...], has_more: bool}`
- `messages.send` `{account, peer, type, body, reply_to_id?, reply_to_jid?, thread_id?, oob_url?, oob_desc?}` → `{message: {...}}`
- `messages.correct` `{account, peer, type, replace_id, body}` → `{message: {...}}`
- `messages.react` `{account, peer, type, target_id, emojis: [...]}` → `{ok: true}`
- `messages.retract` `{account, peer, type, target_id, reason?}` → `{ok: true}`
- `messages.mark_read` `{account, peer, message_id?}` → `{unread_total: N}`
- `messages.search` `{query, account?, peer?, limit?}` → `{hits: [...]}`
- `chatstate.send` `{account, peer, type, state}` → `{ok: true}`
- `mam.sync` `{account, peer?, max?}` → `{started: true}`

### MUC & Bookmarks (XEP-0045, XEP-0402)
- `muc.join` `{account, room, nick?, password?}` → `{ok: true}`
- `muc.leave` `{account, room, reason?}` → `{ok: true}`
- `muc.subject` `{account, room, subject}` → `{ok: true}`
- `muc.participants` `{account, room}` → `{participants: [{nick, jid?, affiliation, role, show, status}]}`
- `muc.invite` `{account, room, jid, reason?}` → `{ok: true}`
- `muc.kick` `{account, room, nick, reason?}` → `{ok: true}`
- `muc.ban` `{account, room, jid, reason?}` → `{ok: true}`
- `bookmarks.list` `{account}` → `{bookmarks: [{jid, name?, nick?, autojoin, password?}]}`
- `bookmarks.set` `{account, jid, name?, nick?, autojoin, password?}` → `{ok: true}`
- `bookmarks.remove` `{account, jid}` → `{ok: true}`

### Files, Discovery, Blocking & Debug
- `upload.file` `{account, path, content_type?}` → `{get_url, content_type, size}`
- `blocking.list` `{account}` → `{blocked: [...]}`
- `blocking.block` `{account, jid}` → `{ok: true}`
- `blocking.unblock` `{account, jid}` → `{ok: true}`
- `disco.info` `{account, jid, node?}` → `{identities: [...], features: [...]}`
- `disco.items` `{account, jid, node?}` → `{items: [...]}`
- `vcard.get` `{account, jid}` → `{vcard: {...}}`
- `preview.fetch` `{url}` → `{url, title?, description?, site_name?, content_type?}`
- `debug.subscribe_xml` `{enabled: bool}` → `{ok: true}`
- `debug.xml_tail` `{limit?}` → `{entries: [...]}`

## Events

- `account.state` `{account, state, full_jid?, show?, status?, sm_resumed?, error?}`
- `roster.updated` `{account}`
- `presence.changed` `{account, bare_jid, full_jid, show, status, priority, type}`
- `subscription.request` `{account, jid, nick?, status?}`
- `message.received` `{message: {...}}`
- `message.updated` `{account, peer, id, stanza_id, origin_id, server_id, change, ...}`
- `chatstate.changed` `{account, peer, nick?, state}`
- `muc.state` `{account, room, joined, nick, subject, participants}`
- `bookmarks.updated` `{account, bookmarks}`
- `mam.progress` `{account, peer?, status, fetched, done}`
- `unread.changed` `{total, conversations}`
- `xml.stanza` `{account, direction: "in"|"out", xml, timestamp}`
