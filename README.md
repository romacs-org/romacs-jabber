# romacs-jabber

An Elixir/BEAM-backed XMPP client built natively for [Romacs](https://github.com/romacs-org/romacs): an out-of-process BEAM service over a private `AF_UNIX` NDJSON JSON-RPC 2.0 socket paired with read-only text transcript buffers and a floating glass composer.

## Architecture

- **Elixir/BEAM service (`daemon/`):** per-account `:rest_for_one` OTP supervision trees (`Account.Supervisor` → `Session`, `Connection`, and a `CallSupervisor` DynamicSupervisor slot for future Jingle A/V sessions) with a pure `XMPP.Extension` behaviour and registry (`xmpp/ext/`) plus a `CryptoPipeline` seam (XEP-0380 EME detection today, pluggable OMEMO later).
  - **Transport & Security:** DNS SRV + Direct TLS (XEP-0368) / STARTTLS (RFC 6120), SASL SCRAM-SHA-512 / SCRAM-SHA-256 / SCRAM-SHA-1 / PLAIN, SOCKS5 proxy support (RFC 1928/1929), configurable TLS verification, streaming XML (`Saxy.Partial`), XEP-0198 Stream Management (resumption + bounded unacked replay), XEP-0199 keepalive pings & backoff reconnect.
  - **Core XMPP & Extensions:** RFC 6121 roster/presence/subscriptions, XEP-0030/0115/0128 service discovery & entity caps, XEP-0199/0092/0202/0012 entity info (ping RTT, version, time, last activity), XEP-0054 vCard get/set, XEP-0060/0163 PubSub/PEP, XEP-0084/0153 avatars with bounded disk cache, XEP-0402 Bookmarks 2 (with XEP-0048/0049 Private XML fallback) + autojoin, XEP-0191 blocking, XEP-0280 Carbons, XEP-0313 multi-page MAM archive sync, XEP-0363 HTTP File Upload, XEP-0352 CSI.
  - **Messaging & MUC:** XEP-0045 full MUC (join/part/nick/subject/participants/config forms/roles/affiliations/lists/kick/ban/PMs/recovery), XEP-0249 direct & mediated invites, XEP-0410 MUC self-ping, XEP-0184 receipts, XEP-0333 displayed markers, XEP-0308 corrections, XEP-0444 atomic reactions, XEP-0424/0425 retraction & moderation (including retract-by-occupant), XEP-0461 replies, XEP-0201 threaded conversations, XEP-0245 `/me` actions, XEP-0301 Real-Time Text, XEP-0085 chat states, XEP-0004 Data Forms, XEP-0050 Ad-Hoc Commands, XEP-0077 In-Band Registration, XEP-0055 Jabber Search.
  - **Persistence & Media:** single-writer SQLite WAL + FTS5 archive (`store/`), cached OpenGraph link previews, bounded media fetch, and `emacs-jabber` SQLite history import (`history.import`).
- **Romacs-native UI (`lisp/`):**
  - `romacs-jabber-rpc.el` — JSON-RPC 2.0 client on Romacs's shared `romacs-service` layer (`CONTRACT.md`): connects to a live daemon socket or starts the daemon (`romacs-jabber-service-supervise`: `keeper` when the session runs a keeper, else `child`, or `external`), gates readiness on `accounts.configure`, and reconnects with backoff.
  - `romacs-jabber-roster.el` — conversations & roster dashboard on `romacs-list-mode` (Unread, Rooms, Online, Offline groups, account scoping, live `/` filter, `keymap-popup` menus, live `romacs-key-hints`).
  - `romacs-jabber-chat.el`, `romacs-jabber-chat-format.el`, `romacs-jabber-chat-commands.el` — pure read-only chat & MUC transcript buffers with XEP-0393 styling, syntax-highlighted code slabs, `/me` actions, thread tags, EME encryption badges, reply quotes, reactions, receipts, edits, retractions, OOB attachments, inline image zoom & link previews (`romacs-jabber-media.el`), and `bug-reference-mode`.
  - `romacs-jabber-composer.el` — window-anchored floating glass composer on `romacs-input-session` with draft pills, reply/edit context headers, sent history (`M-p`/`M-n`), MUC nick completion, debounced typing indicators, and optional XEP-0301 RTT.
  - `romacs-jabber-muc.el`, `romacs-jabber-threads.el`, `romacs-jabber-bookmarks.el`, `romacs-jabber-xdata.el`, `romacs-jabber-info.el` — native interactive buffers for MUC management & participants, XEP-0201 thread browsers & scoped thread buffers, bookmark management, XEP-0004 form editing, aggregate entity info/vCard/disco/ad-hoc commands/registration/directory search.
  - `romacs-jabber-presence.el`, `romacs-jabber-alerts.el`, `romacs-jabber-uri.el` — idle autoaway/XA, desktop notifications with avatars, compact/detailed mode-line indicator, `xmpp:` URI handler (`url-xmpp`).
  - `romacs-jabber-worker.el`, `romacs-jabber-search.el`, `romacs-jabber-console.el` — worker-VM batch styling, instant SQLite FTS5 search, live XML stanza console.

See [PROTOCOL.md](PROTOCOL.md) for the complete JSON-RPC 2.0 wire contract.

## Building

Requires Elixir 1.18+ / Erlang/OTP 28+ (or `nix develop`):

```sh
nix develop --command make build
```

This builds a self-contained OTP release at `daemon/_build/prod/rel/romacs_jabber`, launched via `bin/romacs-jabber-daemon` (no Elixir toolchain needed at runtime).

## Romacs Configuration

```elisp
(use-package romacs-jabber
  :load-path "/path/to/romacs-jabber/lisp"
  :custom
  (romacs-jabber-backlog-number 300)
  (romacs-jabber-default-resource "romacs")
  (romacs-jabber-bug-reference-alist
   '(("dev@conference\\.example\\.org"
      "\\(#\\([0-9]+\\)\\)"
      "https://codeberg.org/example/project/issues/%s")))
  :config
  (setq romacs-jabber-accounts
        `(("alice@example.org"
           :password ,(lambda ()
                        (auth-source-pass-get 'secret "xmpp/example.org/alice"))
           ;; Optional SOCKS5 proxy and TLS verification override:
           ;; :proxy (:type "socks5" :host "127.0.0.1" :port 9050)
           ;; :verify-tls t
           :auto-connect t)))
  (romacs-jabber-mode-line-mode 1)
  :bind-keymap (("C-x C-j" . romacs-jabber-global-map)))
```

Open with `M-x romacs-jabber` (or `C-x C-j C-r`). In chat buffers, start typing or yanking to open the floating composer, and press `C-c C-o` for the `keymap-popup` menu. Import an existing `emacs-jabber` SQLite archive with `M-x romacs-jabber-import-history`.

## Testing

```sh
nix develop --command make test
```
