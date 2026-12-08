# romacs-jabber

Elixir/BEAM-backed XMPP client built natively for [Romacs](https://github.com/romacs-org/romacs).

Before making architectural, protocol, or UI changes, read `CONTRACT.md` and `doc/ui.org` from `romacs-org/romacs` (a local checkout if available, otherwise from GitHub) alongside this repository's `PROTOCOL.md`.

## Boundary & architecture

- **Elixir/BEAM (`daemon/`):** owns all network I/O, DNS SRV, TLS/STARTTLS, SASL, streaming XML parsing, XEP state, reconnect/backoff, and single-writer SQLite WAL + FTS5 persistence over a private `AF_UNIX` NDJSON JSON-RPC 2.0 socket.
- **Emacs Lisp (`lisp/`):** stays strictly non-blocking on the main VM. Keep formatting, state transitions, and parsing pure with effects at thin RPC/UI edges. Offload heavy batch transcript styling to worker VMs (`romacs-jabber-worker.el`).
- **Keep it simple:** prefer small functions, one mechanism per job, and deleting code over layering workarounds.

## UI & Emacs-native conventions

- **Chat buffers (`lisp/romacs-jabber-chat.el`):** follow Romacs's `romacs-agent-log-mode` pattern — a flush-left read-only text buffer (`fundamental-mode`, `buffer-read-only t`, normal cursor, `word-wrap t`, `truncate-lines nil`) with a floating glass composer (`romacs-jabber-composer.el` on `romacs-input-session`).
  - Typing or yanking in a chat buffer opens the floating composer without wiping an active draft; `RET` follows a URL at point or opens the composer; `M-n`/`M-p` step messages; chat actions live on Emacs-native `C-c` bindings and `C-c C-o` (`keymap-popup`).
  - Render flush-left at column 0. Never rely on `wrap-prefix` or fake multi-space body gutters (Romacs's hosted layout refuses `wrap-prefix` and long URLs/paragraphs break cleanly only from column 0).
- **Faces (`lisp/romacs-jabber-look.el`):** derive all colours from the active theme via Oklch helpers — zero raw hex colours anywhere in `lisp/`. Preserve hue separation across dark and light themes.
- **Aesthetic:** stay between a terminal chat and a minimal native GUI — crisp, quiet, hacker-friendly, no chrome clutter or footers.

## Invariants & traps

- **Never steal point or scramble order:** incoming messages, edits, older-history paging, and MAM reloads must keep chronological `(timestamp, id)` order and preserve reading position when scrolled up.
- **Never silently discard drafts:** preserve unsent send/reply/edit text across mode switches, upload URL appends, and failed RPC sends (stash or `kill-new` with a message).
- **XMPP wire rules:** target `server_id` in MUC and `origin_id`/`stanza_id` in 1:1 chats; strip nested `>`/`>>` reply fallbacks when `reply_preview` is shown; deduplicate OOB attachment URLs via substring match against the message body; fontify depth-1 (`>`) and depth-2+ (`>>`/`>>>`/`> >`) quotes while leaving operators like `>=` alone.
- **Untrusted input:** never intern code-fence language strings into mode symbols; use the explicit allowlist in `romacs-jabber-look--lang-modes`.

## Workflow & verification

- **Elisp tests:** `make test-elisp` (uses `romacs` on `PATH` or `ROMACS=...`; add `ELISP_LOAD_PATH=<romacs>/lisp/session` when the binary does not ship `romacs-service`).
- **Elixir tests:** `make test-elixir` (or `nix develop --no-write-lock-file --command make test-elixir`).
- **Daemon release build:** `nix develop --no-write-lock-file --command make build` after any `daemon/` change.
- **Visual checks:** for UI changes, capture dark and light themes with `test/capture_ui.py --out DIR` (set `ROMACS_HEADLESS` or pass `--headless` / have `romacs-headless` on `PATH`) using realistic wrapping paragraphs, inline upload URLs, and nested `>>`/`>` quotes, and inspect the rendered PNGs.
- **Public hygiene:** keep tests, docs, and fixtures on `example.org` with synthetic nicknames — never commit personal JIDs, hostnames, secrets, or hardcoded local paths.
