# romacs-jabber

An Elixir/BEAM-backed XMPP client built natively for [Romacs](https://github.com/romacs-org/romacs): an out-of-process BEAM service over a private `AF_UNIX` NDJSON JSON-RPC 2.0 socket paired with read-only text transcript buffers and a floating glass composer.

## Architecture

- **Elixir/BEAM service (`daemon/`):** owns everything Elisp should never block on — DNS SRV + Direct TLS (XEP-0368) / STARTTLS (RFC 6120), SASL SCRAM-SHA-256 / SCRAM-SHA-1 / PLAIN, streaming XML parsing (`Saxy.Partial`), XEP-0198 Stream Management (resumption + unacked replay), XEP-0199 keepalive pings & backoff reconnect, RFC 6121 roster/presence/subscriptions, XEP-0280 Carbons, XEP-0045 MUC (including instant-room unlock), XEP-0402 Bookmarks 2 + autojoin, XEP-0313 MAM background archive sync, XEP-0184 receipts, XEP-0333 displayed chat markers, XEP-0308 corrections, XEP-0444 reactions, XEP-0424/0425 retraction & moderation, XEP-0461 replies, XEP-0085 chat states, XEP-0352 CSI, XEP-0191 blocking, XEP-0363 HTTP File Upload, XEP-0030 service discovery, XEP-0054 vCard, cached OpenGraph link previews, and a single-writer SQLite WAL + FTS5 archive.
- **Romacs-native UI (`lisp/`):**
  - `romacs-jabber-rpc.el` — non-blocking Unix socket NDJSON JSON-RPC 2.0 client (uses `romacs-agent-rpc` when available), auto-discovers and spawns the detached daemon, reconnects with backoff.
  - `romacs-jabber-roster.el` — conversations & roster dashboard on `romacs-list-mode` (Unread, Rooms, Online, Offline groups, live `/` filter, `keymap-popup` menus, live `romacs-key-hints`).
  - `romacs-jabber-chat.el` — pure read-only chat & MUC transcript buffers with XEP-0393 styling, syntax-highlighted code blocks, reply quotes, reactions, receipts, edits, retractions, OOB attachments, and `bug-reference-mode`.
  - `romacs-jabber-composer.el` — window-anchored floating glass composer on `romacs-input-session` with draft pills, reply/edit context headers, MUC `@nick` completion, and debounced typing indicators.
  - `romacs-jabber-worker.el` — dispatches large batch transcript styling to Romacs worker VMs (`isolate-spawn`) so the main VM never stalls.
  - `romacs-jabber-search.el` — instant SQLite FTS5 full-text search across all chats.
  - `romacs-jabber-console.el` — live XMPP XML stanza console (`M-x romacs-jabber-console`).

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
           :auto-connect t)))
  (romacs-jabber-mode-line-mode 1)
  :bind-keymap (("C-x C-j" . romacs-jabber-global-map)))
```

Open with `M-x romacs-jabber` (or `C-x C-j C-r`). In chat buffers, start typing or yanking to open the floating composer, and press `C-c C-o` for the `keymap-popup` menu.

## Testing

```sh
nix develop --command make test
```
