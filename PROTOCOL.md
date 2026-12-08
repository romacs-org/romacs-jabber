# romacs-jabber Service Protocol

`romacs-jabber` follows Romacs's `CONTRACT.md` out-of-process service boundary:
the Elixir/BEAM daemon owns XMPP transport (SRV, Direct TLS, STARTTLS, SOCKS5),
SASL (`SCRAM-SHA-512`, `SCRAM-SHA-256`, `SCRAM-SHA-1`, `PLAIN`), XML parsing,
XEP-0198 Stream Management, modular `XMPP.Extension` pipeline, MAM multi-page
sync, HTTP uploads, media/avatar/link caches, and the SQLite+FTS5 store.
Romacs Lisp owns commands, policy, keymaps, worker-VM formatting, and native UI
surfaces (`romacs-list-mode`, `romacs-input-session`, `keymap-popup`).

The BEAM is never loaded in-process via libffi.

## Transport & Discovery

- **Socket:** private `AF_UNIX` stream socket at
  `$XDG_RUNTIME_DIR/romacs/services/jabber.sock` (directory mode `0700`, socket
  mode `0600`). Configurable via `ROMACS_JABBER_SOCKET`.
- **Database:** SQLite in WAL mode with FTS5 at
  `$XDG_DATA_HOME/romacs-jabber/jabber.db` (configurable via `ROMACS_JABBER_DB`).
  The daemon is the sole writer.
- **Framing:** NDJSON (one UTF-8 JSON object per newline, JSON-RPC 2.0), max
  line `1048576` bytes. First line on accept is a `hello` object whose
  `capabilities` list is derived dynamically from registered routes and
  `XMPP.Extension` modules.

## Methods

### Accounts & Presence
- `accounts.configure` `{accounts: [{jid, password?, resource?, server?, port?, connection_type?, auto_connect?, proxy?, verify_tls?, connect_timeout?}]}` → `{accounts: [...]}`
- `accounts.connect` `{account?}` → `{connecting: [...]}`
- `accounts.disconnect` `{account?}` → `{disconnected: [...]}`
- `accounts.status` `{}` → `{accounts: [...], unread: {...}}`
- `presence.set` `{account?, show, status?, priority?}` → `{ok: true}`
- `csi.set` `{account?, state: "active"|"inactive"}` → `{ok: true}`

### Roster & Conversations
- `roster.list` `{account?}` → `{accounts, contacts, rooms, bookmarks, pending_subscriptions, unread}`
- `roster.add` / `roster.rename` `{account, jid, name?, groups?}` → `{ok: true}`
- `roster.remove` `{account, jid}` → `{ok: true}`
- `roster.subscription` `{account, jid, action}` → `{ok: true}`
- `conversations.list` `{account?}` → `{conversations: [...]}`

### Messages, Threads, Archive & RTT
- `messages.list` `{account, peer, before_id?, limit?, thread_id?}` → `{messages: [...], has_more: bool}`
- `messages.send` `{account, peer, type, body, is_muc_pm?, subject?, reply_to_id?, reply_to_jid?, thread_id?, thread_parent_id?, oob_url?, oob_desc?}` → `{message: {...}}`
- `messages.correct` `{account, peer, type, replace_id, body, thread_id?}` → `{message: {...}}`
- `messages.react` `{account, peer, type, target_id, emojis: [...]}` → `{ok: true}`
- `messages.retract` `{account, peer, type, target_id, moderate?, reason?}` → `{ok: true}` (explicit `moderate: true` sends XEP-0425 moderation IQ in MUC)
- `messages.mark_read` `{account, peer, type?, message_id?}` → `{unread_total: N, unread: {...}}`
- `messages.search` `{query, account?, peer?, limit?}` → `{hits: [...]}`
- `chatstate.send` `{account, peer, type, state, thread_id?}` → `{ok: true}`
- `rtt.send` `{account, peer, type, seq, event, text?}` → `{ok: true}`
- `threads.list` `{account, peer}` → `{threads: [...]}`
- `threads.create` `{account, peer, thread_id?, parent_id?, title?}` → `{thread: {...}}`
- `threads.set_title` `{account, peer, thread_id, title}` → `{thread: {...}}`
- `mam.sync` `{account, peer?, direction?, max?, max_pages?}` → `{started: true}` (`direction: "backfill"` walks older unfetched pages)
- `history.import` `{path, account?}` → `{inserted, skipped, total}`

### MUC & Bookmarks (XEP-0045, 0249, 0402, 0048/0049, 0410, 0425)
- `muc.join` `{account, room, nick?, password?}` → `{ok: true}`
- `muc.leave` `{account, room, reason?}` → `{ok: true}`
- `muc.nick` `{account, room, nick}` → `{ok: true}`
- `muc.subject` `{account, room, subject}` → `{ok: true}`
- `muc.participants` `{account, room}` → `{participants, subject, nick, joined}`
- `muc.invite` `{account, room, jid, reason?, password?, mediated?}` → `{ok: true}`
- `muc.kick` `{account, room, nick, reason?}` → `{ok: true}`
- `muc.ban` `{account, room, jid, reason?}` → `{ok: true}`
- `muc.set_role` `{account, room, nick, role, reason?}` → `{ok: true}`
- `muc.set_affiliation` `{account, room, jid, affiliation, reason?}` → `{ok: true}`
- `muc.affiliations_list` `{account, room, affiliation}` → `{items: [...]}`
- `muc.config_get` `{account, room}` → `{room, form}`
- `muc.config_set` `{account, room, fields: [...]}` → `{ok: true}`
- `muc.config_cancel` `{account, room}` → `{ok: true}`
- `muc.retract_by_occupant` `{account, room, occupant, reason?, limit?}` → `{requested: N}`
- `bookmarks.list` `{account}` → `{bookmarks: [...], backend: "pep"|"private"|"unknown"}`
- `bookmarks.set` `{account, jid, name?, nick?, autojoin, password?}` → `{ok: true}`
- `bookmarks.remove` `{account, jid}` → `{ok: true}`

### Discovery, Entity Info, Forms, PubSub, Avatars, Media & Blocking
- `disco.info` `{account, jid, node?}` → `{from, node, identities, features, forms}`
- `disco.items` `{account, jid, node?}` → `{items: [...]}`
- `info.ping` `{account, jid}` → `{jid, rtt_ms, ok}`
- `info.version` `{account, jid}` → `{jid, name, version, os}`
- `info.time` `{account, jid}` → `{jid, tzo, utc}`
- `info.last_activity` `{account, jid}` → `{jid, seconds, status}`
- `info.resources` `{account, jid}` → `{resources: [...]}`
- `vcard.get` `{account, jid?}` → `{vcard: {...}}`
- `vcard.set` `{account, vcard: {...}}` → `{ok: true}`
- `ahc.list` `{account, jid}` → `{jid, commands: [...]}`
- `ahc.execute` `{account, jid, node, action?, sessionid?, fields?}` → `{jid, node, sessionid, status, actions, default_action, notes, form}`
- `register.get` / `register.submit` / `register.remove` `{account, jid, ...}`
- `directory.get` / `directory.search` `{account, jid?, ...}`
- `pubsub.items` / `pubsub.publish` / `pubsub.retract` / `pubsub.subscribe` / `pubsub.unsubscribe` / `pubsub.delete`
- `avatar.get` / `avatar.fetch` / `avatar.publish` `{account, jid|path, ...}`
- `upload.file` `{account, path, content_type?}` → `{get_url, content_type, size, filename}`
- `preview.fetch` `{url}` → `{url, title?, description?, site_name?, content_type?}`
- `media.fetch` `{url, max_bytes?}` → `{url, path, content_type, size, cached}`
- `blocking.list` / `blocking.block` / `blocking.unblock` `{account, jid?}`
- `debug.subscribe_xml` `{enabled: bool}` / `debug.xml_tail` `{limit?}`

## Events

- `account.state`, `roster.updated`, `presence.changed`, `subscription.request`
- `message.received`, `message.updated`, `chatstate.changed`, `rtt.updated`
- `thread.updated`, `muc.state`, `muc.invite`, `muc.error`, `bookmarks.updated`
- `blocking.updated`, `avatar.updated`, `mam.progress`, `unread.changed`
- `call.propose` / `call.unsupported` (extension seam for future Jingle A/V)
- `xml.stanza`

## Future Extension Seams

- **Encryption (e.g. OMEMO XEP-0384):** `RomacsJabber.XMPP.CryptoPipeline` currently detects XEP-0380 EME and legacy encrypted elements and surfaces `encryption` metadata; pluggable decrypt codecs can be registered alongside a PEP/device extension in `XMPP.Extension.Registry` without changing `Account.Session`.
- **Audio/Video Calls (Jingle XEP-0166/0167/0176/0353):** `RomacsJabber.XMPP.Ext.Jingle` surfaces `call.unsupported` (replying `feature-not-implemented`) on incoming Jingle IQs and `call.propose` on XEP-0353 proposals without advertising `urn:xmpp:jingle:1`; future call sessions spawn under `Account.Supervisor.calls_via/1` and delegate media streams to an external sidecar per `CONTRACT.md`.
