#!/usr/bin/env python3
"""Capture multi-theme Wayland UI screenshots of romacs-jabber via romacs-headless."""
from __future__ import annotations

import argparse
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
LISP = ROOT / "lisp"
THEMES = (
    "omarchy-matte-black",
    "omarchy-flexoki-light",
    "omarchy-nord",
    "omarchy-tokyo-night",
)

SEED_EL = f""";;; Seed fixtures for romacs-jabber headless UI capture  -*- lexical-binding: t; -*-
(add-to-list 'load-path "{LISP}")
(require 'romacs-jabber)

(defvar rj-ui--roster nil)
(defvar rj-ui--chat nil)

(defun rj-ui--seed-roster ()
  (let* ((acc (romacs-jabber-rpc-object
               "account" "me@example.org" "state" "connected"
               "show" "online" "status" "hacking on Romacs"))
         (c1 (romacs-jabber-rpc-object
              "account" "me@example.org" "jid" "bob@example.org"
              "name" "bob" "show" "online" "status" "reading the BEAM book"
              "unread" 2 "mentions" 0))
         (c2 (romacs-jabber-rpc-object
              "account" "me@example.org" "jid" "carol@example.org"
              "name" "carol" "show" "online" "status" "balancing parens"
              "unread" 0 "mentions" 0))
         (c3 (romacs-jabber-rpc-object
              "account" "me@example.org" "jid" "emma@example.org"
              "name" "Emma" "show" "away" "status" "in lecture"
              "unread" 0 "mentions" 0))
         (c4 (romacs-jabber-rpc-object
              "account" "me@example.org" "jid" "alice@example.org"
              "name" "Alice" "show" "offline" "status" ""
              "unread" 0 "mentions" 0))
         (r1 (romacs-jabber-rpc-object
              "account" "me@example.org" "jid" "dev@conference.example.org"
              "name" "Romacs Dev" "joined" t "unread" 3 "mentions" 1
              "participant_count" 42 "subject" "Emacs, Elixir & Lisp machines"))
         (r2 (romacs-jabber-rpc-object
              "account" "me@example.org" "jid" "xmpp@conference.example.org"
              "name" "xmpp-dev" "joined" t "unread" 0 "mentions" 0
              "participant_count" 19 "subject" "XMPP client development"))
         (r3 (romacs-jabber-rpc-object
              "account" "me@example.org" "jid" "sprints@conference.example.org"
              "name" "XMPP Sprints" "joined" t "unread" 0 "mentions" 0
              "participant_count" 23 "subject" "Release planning"))
         (data (romacs-jabber-rpc-object
                "accounts" (list acc)
                "contacts" (list c1 c2 c3 c4)
                "rooms" (list r1 r2 r3)
                "unread" (romacs-jabber-rpc-object "total" 5)
                "pending_subscriptions" nil))
         (buf (get-buffer-create romacs-jabber-roster-buffer-name)))
    (with-current-buffer buf
      (unless (derived-mode-p 'romacs-jabber-roster-mode)
        (romacs-jabber-roster-mode))
      (setq romacs-jabber-roster--data data)
      (romacs-jabber-roster--redraw t))
    buf))

(defun rj-ui--seed-chat ()
  (let* ((now (truncate (float-time)))
         (yday (- now 86400))
         (m1 (romacs-jabber-rpc-object
              "id" 1 "account" "me@example.org" "peer" "dev@conference.example.org"
              "type" "groupchat" "direction" "in" "sender_nick" "alice"
              "stanza_id" "s1"
              "body" "https://upload.example.org/files/7f3c8e91-4a22-4f9a-8c3e-screenshot-2026-12-07.png debacle I just found out about while testing visual-line wrapping on long XMPP messages with inline upload URLs"
              "oob" (list (romacs-jabber-rpc-object "url" "https://upload.example.org/files/7f3c8e91-4a22-4f9a-8c3e-screenshot-2026-12-07.png"))
              "timestamp" (- yday 300)))
         (m2 (romacs-jabber-rpc-object
              "id" 2 "account" "me@example.org" "peer" "dev@conference.example.org"
              "type" "groupchat" "direction" "out" "sender_nick" "me"
              "stanza_id" "s2" "body" "Yep! Moving XMPP to an Elixir/BEAM service over a Unix socket keeps the editor non-blocking."
              "timestamp" (- yday 120) "delivered_at" (- yday 119) "displayed_at" (- yday 115)))
         (m3 (romacs-jabber-rpc-object
              "id" 3 "account" "me@example.org" "peer" "dev@conference.example.org"
              "type" "groupchat" "direction" "in" "sender_nick" "bob"
              "stanza_id" "s3"
              "body" ">> me: Moving XMPP to an Elixir/BEAM service over a Unix socket so the editor never stalls.\\n> Does `XEP-0198` stream resumption survive editor restarts cleanly?\\nYes — BEAM outlives the editor process and replays unacked stanzas on reconnect without dropping a single message."
              "timestamp" (- now 600)
              "reactions" (list (romacs-jabber-rpc-object "emoji" "🔥" "count" 3 "senders" '("bob" "alice" "emma"))
                                (romacs-jabber-rpc-object "emoji" "👍" "count" 1 "senders" '("me")))))
         (m4 (romacs-jabber-rpc-object
              "id" 4 "account" "me@example.org" "peer" "dev@conference.example.org"
              "type" "groupchat" "direction" "out" "sender_nick" "me"
              "stanza_id" "s4" "edited" t
              "body" "Exact handler in the daemon:\\n```elixir\\ndef handle_sm_resumed(state, h), do: replay_unacked(ack(state, h))\\n```"
              "timestamp" (- now 480) "delivered_at" (- now 479) "displayed_at" (- now 470)))
         (m5 (romacs-jabber-rpc-object
              "id" 5 "account" "me@example.org" "peer" "dev@conference.example.org"
              "type" "groupchat" "direction" "out" "sender_nick" "me"
              "stanza_id" "s5" "body" "And zero DB lock stalls with SQLite WAL + FTS5."
              "thread_id" "arch-review"
              "timestamp" (- now 420) "delivered_at" (- now 419)))
         (m6 (romacs-jabber-rpc-object
              "id" 6 "account" "me@example.org" "peer" "dev@conference.example.org"
              "type" "groupchat" "direction" "in" "sender_nick" "carol"
              "stanza_id" "s6" "reply_to_id" "s5"
              "reply_preview" (romacs-jabber-rpc-object "sender_nick" "me" "body" "And zero DB lock stalls with SQLite WAL + FTS5.")
              "body" "> And zero DB lock stalls with SQLite WAL + FTS5.\\nShip it! Check https://example.org/romacs-benchmarks/ for the full benchmarks."
              "timestamp" (- now 120)))
         (m7 (romacs-jabber-rpc-object
              "id" 7 "account" "me@example.org" "peer" "dev@conference.example.org"
              "type" "groupchat" "direction" "in" "sender_nick" "emma"
              "stanza_id" "s7"
              "body" "/me pours coffee and watches XEP-0198 replay cleanly"
              "timestamp" (- now 60)))
         (msgs (list m1 m2 m3 m4 m5 m6 m7))
         (buf (get-buffer-create "*jabber:#Romacs Dev*")))
    (with-current-buffer buf
      (unless (derived-mode-p 'romacs-jabber-chat-mode)
        (romacs-jabber-chat-mode))
      (setq romacs-jabber-chat--account "me@example.org"
            romacs-jabber-chat--peer "dev@conference.example.org"
            romacs-jabber-chat--type "groupchat"
            romacs-jabber-chat--title "Romacs Dev"
            romacs-jabber-chat--subject "Emacs, Elixir & Lisp machines"
            romacs-jabber-chat--participants (make-list 42 (romacs-jabber-rpc-object "nick" "member"))
            romacs-jabber-chat--has-more nil)
      (romacs-jabber-chat--set-messages msgs)
      (romacs-jabber-worker-style-batch
       msgs (lambda (styled) (romacs-jabber-chat--render-all buf styled t))))
    buf))

(defun rj-ui--hide-composer ()
  (when (buffer-live-p rj-ui--chat)
    (with-current-buffer rj-ui--chat
      (when romacs-jabber-composer--session
        (when (buffer-live-p (romacs-input-session-buffer romacs-jabber-composer--session))
          (with-current-buffer (romacs-input-session-buffer romacs-jabber-composer--session)
            (let ((inhibit-modification-hooks t)) (erase-buffer))))
        (romacs-input-hide romacs-jabber-composer--session t)))))

(defun rj-ui-init ()
  (setq rj-ui--roster (rj-ui--seed-roster)
        rj-ui--chat (rj-ui--seed-chat)
        romacs-jabber--unread-total 5)
  (romacs-jabber-mode-line-mode 1)
  t)

(defun rj-ui-show (state)
  (pcase state
    ('roster
     (rj-ui--hide-composer)
     (delete-other-windows)
     (switch-to-buffer rj-ui--roster)
     (with-current-buffer rj-ui--roster
       (romacs-jabber-roster--redraw t)))
    ('chat
     (rj-ui--hide-composer)
     (delete-other-windows)
     (switch-to-buffer rj-ui--chat)
     (with-current-buffer rj-ui--chat
       (romacs-jabber-chat--goto-last-message (selected-window))
       (set-window-start (selected-window) (point-min) t)))
    ('composer
     (delete-other-windows)
     (switch-to-buffer rj-ui--chat)
     (with-current-buffer rj-ui--chat
       (romacs-jabber-chat--goto-last-message (selected-window))
       (romacs-jabber-composer-open rj-ui--chat '(:mode send) "")))
    ('composer-reply
     (with-current-buffer rj-ui--chat
       (when-let* ((pos (text-property-any (point-min) (point-max) 'romacs-jabber-msg-span 3)))
         (goto-char pos))
       (romacs-jabber-composer-open
        rj-ui--chat
        '(:mode reply :id "s3" :jid "dev@conference.example.org"
          :preview "bob: Yes — BEAM outlives the editor process and replays unacked stanzas on reconnect without dropping a single message.")
        "Yes — survives restarts seamlessly!")))
    ('composer-edit
     (with-current-buffer rj-ui--chat
       (when-let* ((pos (text-property-any (point-min) (point-max) 'romacs-jabber-msg-span 5)))
         (goto-char pos))
       (let ((inhibit-message t))
         (romacs-jabber-composer-open
          rj-ui--chat
          '(:mode edit :id "s5" :preview "And zero DB lock stalls with SQLite WAL + FTS5.")
          "And zero DB lock stalls with SQLite WAL + FTS5.")))))
  state)
"""


def find_headless(cli_arg: str | None) -> str:
    if cli_arg:
        return cli_arg
    env_path = os.environ.get("ROMACS_HEADLESS")
    if env_path and Path(env_path).is_file():
        return env_path
    found = shutil.which("romacs-headless")
    if found:
        return found
    raise SystemExit("romacs-headless not found (set ROMACS_HEADLESS or pass --headless PATH)")


def run_hl(headless: str, *args: str) -> None:
    res = subprocess.run([headless, *args], text=True, capture_output=True)
    if res.returncode != 0:
        sys.stderr.write(res.stdout)
        sys.stderr.write(res.stderr)
        raise SystemExit(res.returncode)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--out", required=True, help="Output directory for PNG screenshots")
    ap.add_argument("--headless", default=None, help="Path to romacs-headless")
    ap.add_argument("--themes", default=",".join(THEMES), help="Comma-separated themes")
    ap.add_argument("--size", default="1280x800", help="Compositor WxH")
    ap.add_argument("--id", default="rjui", help="Headless session id")
    args = ap.parse_args()

    headless = find_headless(args.headless)
    out_dir = Path(args.out).resolve()
    out_dir.mkdir(parents=True, exist_ok=True)
    themes = [t.strip() for t in args.themes.split(",") if t.strip()]

    with tempfile.NamedTemporaryFile("w", suffix=".el", delete=False) as tf:
        tf.write(SEED_EL)
        seed_path = Path(tf.name)

    try:
        # Start on a theme different from themes[0] so every shot's first theme
        # performs a real face transition and triggers a guaranteed repaint.
        start_theme = "omarchy-gruvbox" if themes[0] != "omarchy-gruvbox" else "omarchy-nord"
        run_hl(
            headless, "start",
            "--id", args.id,
            "--owner", "romacs-jabber",
            "--size", args.size,
            "--theme", start_theme,
            "--host-fonts",
            "--init", str(seed_path),
            "--eval", "(rj-ui-init)",
        )
        for state in ("roster", "chat", "composer", "composer-reply", "composer-edit"):
            run_hl(headless, "eval", "--id", args.id, f"(rj-ui-show '{state})")
            run_hl(
                headless, "shot",
                "--id", args.id,
                "--themes", ",".join(themes),
                "--out-dir", str(out_dir),
                "--prefix", state,
            )
            for theme in themes:
                print(out_dir / f"{theme}-{state}.png")
    finally:
        subprocess.run([headless, "stop", "--id", args.id], capture_output=True)
        seed_path.unlink(missing_ok=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
