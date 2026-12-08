;;; romacs-jabber.el --- Elixir-backed XMPP client for Romacs  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Author: Thanos Apollo <public@thanosapollo.org>
;; Version: 0.2.0
;; Package-Requires: ((emacs "29.1") (keymap-popup "0.2"))
;; Keywords: comm, xmpp

;;; Commentary:
;; `romacs-jabber' is an XMPP client whose protocol, TLS/SOCKS5/SCRAM transport,
;; Stream Management, XEP extension pipeline, MAM archive sync, HTTP Upload,
;; media/avatar cache, and SQLite+FTS5 store live in a supervised Elixir/BEAM
;; service (CONTRACT.md), while Romacs Lisp owns commands, keymaps, worker-VM
;; styling, and native Romacs UI surfaces.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'keymap-popup)
(require 'romacs-jabber-rpc)
(require 'romacs-jabber-look)
(require 'romacs-jabber-worker)
(require 'romacs-jabber-xdata)
(require 'romacs-jabber-media)
(require 'romacs-jabber-alerts)
(require 'romacs-jabber-presence)
(require 'romacs-jabber-info)
(require 'romacs-jabber-bookmarks)
(require 'romacs-jabber-threads)
(require 'romacs-jabber-composer)
(require 'romacs-jabber-chat-format)
(require 'romacs-jabber-muc)
(require 'romacs-jabber-chat)
(require 'romacs-jabber-roster)
(require 'romacs-jabber-search)
(require 'romacs-jabber-console)
(require 'romacs-jabber-uri)

(defgroup romacs-jabber nil
  "Elixir-backed XMPP client for Romacs."
  :group 'applications
  :prefix "romacs-jabber-")

(defcustom romacs-jabber-autostart nil
  "When non-nil, connect to the daemon and accounts after startup idle."
  :type 'boolean
  :group 'romacs-jabber)

(defcustom romacs-jabber-csi-idle-seconds 120
  "Seconds of Emacs idle time before signalling XEP-0352 CSI inactive."
  :type 'natnum
  :group 'romacs-jabber)

;;; Shared unread / account state

(defvar romacs-jabber--unread-total 0
  "Total unread message count across all accounts.")

(defvar romacs-jabber--unread-conversations nil
  "List of unread conversation hash tables from `unread.changed'.")

(defvar romacs-jabber--accounts-state nil
  "Latest list of account status hash tables.")

(defvar romacs-jabber--csi-timer nil
  "Idle timer driving XEP-0352 Client State Indication.")

(defvar romacs-jabber--csi-inactive nil
  "Non-nil while CSI inactive has been sent.")

;;; Mode line indicator

(defvar romacs-jabber-mode-line-string ""
  "Mode-line / status-bar indicator for `romacs-jabber-mode-line-mode'.")
(put 'romacs-jabber-mode-line-string 'risky-local-variable t)

(defun romacs-jabber--update-mode-line ()
  "Recompute `romacs-jabber-mode-line-string' from live unread state."
  (setq romacs-jabber-mode-line-string
        (romacs-jabber-alerts-format-mode-line
         romacs-jabber--unread-total
         romacs-jabber--unread-conversations
         romacs-jabber--accounts-state))
  (force-mode-line-update t))

;;;###autoload
(define-minor-mode romacs-jabber-mode-line-mode
  "Display `romacs-jabber' unread count and status in the mode line."
  :global t
  :group 'romacs-jabber
  (if romacs-jabber-mode-line-mode
      (progn
        (add-to-list 'global-mode-string '("" romacs-jabber-mode-line-string) t)
        (romacs-jabber--update-mode-line))
    (setq global-mode-string
          (delete '("" romacs-jabber-mode-line-string) global-mode-string))
    (force-mode-line-update t)))

;;; Central event router

(defun romacs-jabber--on-event (method params)
  "Central handler routing daemon push event METHOD with PARAMS."
  (romacs-jabber-chat-handle-event method params)
  (pcase method
    ("xml.stanza"
     (romacs-jabber-console--append params))
    ("avatar.updated"
     (romacs-jabber-media-handle-avatar-event params))
    ("message.received"
     (when-let* ((msg (gethash "message" params)))
       (romacs-jabber-alerts-dispatch-message msg))
     (romacs-jabber-roster-schedule-refresh))
    ("unread.changed"
     (setq romacs-jabber--unread-total (or (gethash "total" params) 0)
           romacs-jabber--unread-conversations (gethash "conversations" params))
     (romacs-jabber--update-mode-line)
     (romacs-jabber-roster-schedule-refresh))
    ("account.state"
     (romacs-jabber-rpc-request
      "accounts.status" nil
      (lambda (res _err)
        (when res
          (setq romacs-jabber--accounts-state (gethash "accounts" res))
          (romacs-jabber--update-mode-line))))
     (romacs-jabber-roster-schedule-refresh))
    ("presence.changed"
     (romacs-jabber-alerts-dispatch-presence params)
     (romacs-jabber-roster-schedule-refresh))
    ((or "roster.updated" "muc.state" "bookmarks.updated" "subscription.request" "blocking.updated")
     (romacs-jabber-roster-schedule-refresh))
    ("muc.invite"
     (romacs-jabber-alerts-dispatch-info 'muc-invite
                                          (format "%s invited you to %s"
                                                  (gethash "from" params) (gethash "room" params)))
     (romacs-jabber-muc-handle-invite params))))

(add-hook 'romacs-jabber-event-functions #'romacs-jabber--on-event)

;;; XEP-0352 CSI idle tracking

(defun romacs-jabber--csi-go-inactive ()
  "Signal CSI inactive when Emacs becomes idle."
  (when (and (romacs-jabber-rpc-connected-p) (not romacs-jabber--csi-inactive))
    (setq romacs-jabber--csi-inactive t)
    (romacs-jabber-rpc-request "csi.set" (romacs-jabber-rpc-object "state" "inactive"))))

(defun romacs-jabber--csi-go-active ()
  "Signal CSI active on user command after idle."
  (when romacs-jabber--csi-inactive
    (setq romacs-jabber--csi-inactive nil)
    (when (romacs-jabber-rpc-connected-p)
      (romacs-jabber-rpc-request "csi.set" (romacs-jabber-rpc-object "state" "active")))))

(defun romacs-jabber--ensure-csi ()
  "Install idle hooks for XEP-0352 Client State Indication."
  (unless romacs-jabber--csi-timer
    (setq romacs-jabber--csi-timer
          (run-with-idle-timer romacs-jabber-csi-idle-seconds t #'romacs-jabber--csi-go-inactive))
    (add-hook 'pre-command-hook #'romacs-jabber--csi-go-active)))

;;; Top-level interactive commands

(defun romacs-jabber--pick-account (&optional account)
  "Return ACCOUNT or prompt when multiple accounts are configured."
  (cond
   ((and (stringp account) (not (string-empty-p account))) account)
   ((= (length romacs-jabber-accounts) 1)
    (let ((first (car romacs-jabber-accounts)))
      (if (stringp first) first (car first))))
   ((> (length romacs-jabber-accounts) 1)
    (completing-read
     "Account: "
     (mapcar (lambda (a) (if (stringp a) a (car a))) romacs-jabber-accounts)
     nil t))
   (t (user-error "Configure `romacs-jabber-accounts' first"))))

;;;###autoload
(defun romacs-jabber ()
  "Open the `romacs-jabber' roster dashboard and connect accounts if needed."
  (interactive)
  (romacs-jabber--ensure-csi)
  (romacs-jabber-rpc-connect)
  (romacs-jabber-roster))

;;;###autoload
(defun romacs-jabber-connect (&optional account)
  "Configure and connect all `romacs-jabber-accounts' (or ACCOUNT)."
  (interactive)
  (unless romacs-jabber-accounts
    (user-error "Configure `romacs-jabber-accounts' first"))
  (romacs-jabber--ensure-csi)
  (romacs-jabber-rpc-request
   "accounts.configure"
   (romacs-jabber-rpc-configure-params)
   (lambda (_res err)
     (if err
         (message "Jabber configure error: %s" (romacs-jabber-rpc-error-message err))
       (romacs-jabber-rpc-request
        "accounts.connect"
        (romacs-jabber-rpc-object "account" (or account :omit))
        (lambda (_r _e)
          (romacs-jabber-roster-schedule-refresh)))))))

;;;###autoload
(defun romacs-jabber-disconnect (&optional account)
  "Disconnect all accounts (or ACCOUNT) while keeping the daemon available."
  (interactive)
  (when (romacs-jabber-rpc-connected-p)
    (romacs-jabber-rpc-request
     "accounts.disconnect"
     (romacs-jabber-rpc-object "account" (or account :omit)))))

;;;###autoload
(defun romacs-jabber-chat-with (jid &optional account)
  "Start or open a 1-on-1 chat with JID on ACCOUNT."
  (interactive "sChat with JID: ")
  (let ((acc (romacs-jabber--pick-account account)))
    (romacs-jabber-chat-open acc jid "chat")))

;;;###autoload
(defun romacs-jabber-join-muc (room &optional nick account)
  "Join MUC ROOM with optional NICK on ACCOUNT and open its chat buffer."
  (interactive "sMUC room JID: \nsNickname (optional): ")
  (let ((acc (romacs-jabber--pick-account account)))
    (romacs-jabber-rpc-request
     "muc.join"
     (romacs-jabber-rpc-object
      "account" acc "room" room
      "nick" (if (and nick (not (string-empty-p nick))) nick :omit)))
    (when romacs-jabber-bookmarks-auto-add
      (romacs-jabber-rpc-request
       "bookmarks.set"
       (romacs-jabber-rpc-object
        "account" acc "jid" room
        "nick" (if (and nick (not (string-empty-p nick))) nick :omit)
        "autojoin" t)))
    (romacs-jabber-chat-open acc room "groupchat")))

;;;###autoload
(defun romacs-jabber-set-presence (show &optional status)
  "Set own XMPP presence SHOW and optional STATUS text across accounts."
  (interactive
   (list (completing-read "Presence: " '("online" "chat" "away" "xa" "dnd") nil t)
         (read-string "Status message (optional): ")))
  (romacs-jabber-presence--send show status))

;;;###autoload
(defun romacs-jabber-import-history (db-path &optional account)
  "Import message history from an `emacs-jabber' SQLite DB-PATH."
  (interactive "femacs-jabber SQLite DB: ")
  (romacs-jabber-rpc-request
   "history.import"
   (romacs-jabber-rpc-object "path" (expand-file-name db-path) "account" (or account :omit))
   (lambda (res err)
     (if err
         (message "History import failed: %s" (romacs-jabber-rpc-error-message err))
       (message "Imported %d messages (%d duplicates skipped)"
                (or (gethash "inserted" res) 0)
                (or (gethash "skipped" res) 0))))))

(defun romacs-jabber--roster-title (account peer)
  "Look up friendly display title for ACCOUNT and PEER from cached roster data, if any."
  (when-let* ((buf (get-buffer romacs-jabber-roster-buffer-name))
              ((buffer-live-p buf))
              (data (buffer-local-value 'romacs-jabber-roster--data buf))
              ((hash-table-p data)))
    (or (cl-loop for r in (gethash "rooms" data)
                 when (and (equal (gethash "account" r) account) (equal (gethash "jid" r) peer))
                 return (gethash "name" r))
        (cl-loop for c in (gethash "contacts" data)
                 when (and (equal (gethash "account" c) account) (equal (gethash "jid" c) peer))
                 return (gethash "name" c)))))

(defun romacs-jabber--conv-key-less-p (a1 p1 a2 p2)
  "Case-insensitive stable ordering on normalized (ACCOUNT . PEER) pairs."
  (let ((na1 (downcase (or a1 "")))
        (np1 (downcase (or p1 "")))
        (na2 (downcase (or a2 "")))
        (np2 (downcase (or p2 ""))))
    (or (string-lessp na1 na2)
        (and (equal na1 na2) (string-lessp np1 np2)))))

(defun romacs-jabber--step-unread (delta)
  "Jump to the next (DELTA > 0) or previous (DELTA < 0) unread conversation."
  (let* ((convs (sort (copy-sequence romacs-jabber--unread-conversations)
                      (lambda (x y)
                        (romacs-jabber--conv-key-less-p
                         (gethash "account" x) (gethash "peer" x)
                         (gethash "account" y) (gethash "peer" y)))))
         (n (length convs)))
    (if (= n 0)
        (message "No unread XMPP messages")
      (let* ((cur-acc (and (boundp 'romacs-jabber-chat--account) romacs-jabber-chat--account))
             (cur-peer (and (boundp 'romacs-jabber-chat--peer) romacs-jabber-chat--peer))
             (pick
              (cond
               ((not (and cur-acc cur-peer))
                (nth (if (< delta 0) (1- n) 0) convs))
               ((> delta 0)
                (or (cl-find-if (lambda (c)
                                  (romacs-jabber--conv-key-less-p
                                   cur-acc cur-peer (gethash "account" c) (gethash "peer" c)))
                                convs)
                    (car convs)))
               (t
                (or (cl-find-if (lambda (c)
                                  (romacs-jabber--conv-key-less-p
                                   (gethash "account" c) (gethash "peer" c) cur-acc cur-peer))
                                (reverse convs))
                    (car (last convs))))))
             (acc (gethash "account" pick))
             (peer (gethash "peer" pick))
             (type (or (gethash "type" pick) "chat"))
             (title (or (gethash "name" pick) (romacs-jabber--roster-title acc peer)))
             (is-pm (or (eq (gethash "is_muc_pm" pick) t)
                        (and (equal type "chat") (stringp peer) (string-match-p "/" peer)))))
        (romacs-jabber-chat-open acc peer type title nil nil is-pm)))))

;;;###autoload
(defun romacs-jabber-next-unread ()
  "Jump to the next conversation with unread messages."
  (interactive)
  (romacs-jabber--step-unread 1))

;;;###autoload
(defun romacs-jabber-prev-unread ()
  "Jump to the previous conversation with unread messages."
  (interactive)
  (romacs-jabber--step-unread -1))

;;;###autoload
(defun romacs-jabber-activity-switch-to ()
  "Switch to any unread conversation via completion."
  (interactive)
  (if (null romacs-jabber--unread-conversations)
      (message "No unread XMPP messages")
    (let* ((choices (mapcar (lambda (c)
                              (cons (format "%s (%d) [%s]"
                                            (gethash "peer" c) (or (gethash "count" c) 0) (gethash "account" c))
                                    c))
                            romacs-jabber--unread-conversations))
           (pick (completing-read "Switch to unread chat: " (mapcar #'car choices) nil t))
           (c (cdr (assoc pick choices)))
           (acc (gethash "account" c))
           (peer (gethash "peer" c))
           (type (or (gethash "type" c) "chat"))
           (is-pm (or (eq (gethash "is_muc_pm" c) t)
                      (and (equal type "chat") (stringp peer) (string-match-p "/" peer)))))
      (romacs-jabber-chat-open acc peer type (romacs-jabber--roster-title acc peer) nil nil is-pm))))

;;; Global keymap & popup

(defvar-keymap romacs-jabber-global-map
  :doc "Global command map for `romacs-jabber' (bindable e.g. to `C-x C-j')."
  "C-r" #'romacs-jabber
  "C-c" #'romacs-jabber-connect
  "C-d" #'romacs-jabber-disconnect
  "C-j" #'romacs-jabber-chat-with
  "C-m" #'romacs-jabber-join-muc
  "C-l" #'romacs-jabber-next-unread
  "C-a" #'romacs-jabber-activity-switch-to
  "C-p" #'romacs-jabber-set-presence
  "C-s" #'romacs-jabber-search
  "C-b" #'romacs-jabber-bookmarks
  "C-i" #'romacs-jabber-get-info
  "C-v" #'romacs-jabber-vcard-edit
  "C-u" #'romacs-jabber-handle-uri
  "?" #'romacs-jabber-global-menu
  "h" #'romacs-jabber-global-menu)

(keymap-popup-annotate romacs-jabber-global-map
  romacs-jabber "Roster"
  romacs-jabber-connect "Connect"
  romacs-jabber-disconnect "Disconnect"
  romacs-jabber-chat-with "Chat with"
  romacs-jabber-join-muc "Join MUC"
  romacs-jabber-next-unread "Next unread"
  romacs-jabber-activity-switch-to "Pick unread"
  romacs-jabber-set-presence "Set presence"
  romacs-jabber-search "Search messages"
  romacs-jabber-bookmarks "Bookmarks"
  romacs-jabber-get-info "Inspect JID"
  romacs-jabber-vcard-edit "Edit vCard"
  romacs-jabber-handle-uri "Open xmpp: URI")

;;;###autoload
(defun romacs-jabber-global-menu ()
  "Show global `romacs-jabber' commands popup."
  (interactive)
  (keymap-popup romacs-jabber-global-map))

(provide 'romacs-jabber)
;;; romacs-jabber.el ends here
