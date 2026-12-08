;;; romacs-jabber-chat.el --- Pure read-only chat & MUC buffers  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Author: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Pure read-only XMPP 1-on-1, MUC, MUC-PM, and XEP-0201 thread transcript
;; buffers modelled on Romacs's `romacs-agent-log-mode': flush-left text buffer
;; with natural word-wrap, floating glass composer (`romacs-jabber-composer'),
;; worker-VM batch styling, inline media/link previews, and `C-c C-o' popups.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'keymap-popup)
(require 'romacs-list)
(require 'goto-addr)
(require 'thingatpt)
(require 'romacs-jabber-rpc)
(require 'romacs-jabber-look)
(require 'romacs-jabber-worker)
(require 'romacs-jabber-composer)
(require 'romacs-jabber-chat-format)
(require 'romacs-jabber-muc)
(require 'romacs-jabber-threads)
(require 'romacs-jabber-media)
(require 'romacs-jabber-info)

(declare-function romacs-jabber "romacs-jabber" ())
(declare-function romacs-jabber--pick-account "romacs-jabber" (&optional account))
(declare-function romacs-jabber-search "romacs-jabber-search" (query &optional account peer))
(declare-function romacs-jabber-next-unread "romacs-jabber" ())
(declare-function romacs-jabber-prev-unread "romacs-jabber" ())

(defcustom romacs-jabber-backlog-number 100
  "Number of messages loaded initially when opening a chat buffer."
  :type 'natnum
  :group 'romacs-jabber)

(defcustom romacs-jabber-bug-reference-alist nil
  "Alist of (PEER-REGEXP BUG-REGEXP URL-FORMAT) enabling `bug-reference-mode'."
  :type '(repeat (list string string string))
  :group 'romacs-jabber)

(defvar romacs-jabber-chat--buffers (make-hash-table :test #'equal)
  "Registry mapping (ACCOUNT PEER THREAD-ID) or (ACCOUNT . PEER) to live chat buffers.")

(defvar-local romacs-jabber-chat--messages nil "Ordered list of rendered message hash tables.")
(defvar-local romacs-jabber-chat--tail nil "Last cons cell of `romacs-jabber-chat--messages' for O(1) append.")
(defvar-local romacs-jabber-chat--last-in-id nil "Cached wire ID of the latest incoming message for O(1) mark-read.")
(defvar-local romacs-jabber-chat--msg-index nil "Hash table from message `id' to message hash table.")
(defvar-local romacs-jabber-chat--entry-index nil "Hash table from message `id' to [CELL PREV-CELL BEG-MARKER] for O(1) updates.")
(defvar-local romacs-jabber-chat--style-gens nil "Per-message style generation counters surviving reloads to reject stale worker results.")
(defvar-local romacs-jabber-chat--styled-cache nil "Per-message styled cache mapping `id' to (RAW-BODY . STYLED-STR).")
(defvar-local romacs-jabber-chat--end-marker nil "Marker right after the last rendered message, before bottom breathing room.")
(defvar-local romacs-jabber-chat--has-more nil "Non-nil when older messages exist in SQLite.")
(defvar-local romacs-jabber-chat--generation 0 "Generation counter guarding async callbacks.")
(defvar-local romacs-jabber-chat--live-updated nil "Hash table mapping message id to load generation when live-updated.")
(defvar-local romacs-jabber-chat--is-muc-pm nil "Non-nil when this chat buffer targets a MUC occupant PM.")
(defvar-local romacs-jabber-chat--pending-full-p nil "Non-nil while a full-JID chat buffer awaits daemon PM vs 1:1 resolution.")
(defvar-local romacs-jabber-chat--reg-key nil "Exact key under which this buffer is stored in `romacs-jabber-chat--buffers'.")
(defvar-local romacs-jabber-chat--pending-live-events nil "Queued bare-peer (KIND . MSG) events captured while `pending-full-p' or `loading-p' is non-nil.")
(defvar-local romacs-jabber-chat--loading-p nil "Non-nil while an initial or reload history page is still in flight.")
(defvar-local romacs-jabber-chat--load-failed-p nil "Non-nil when the last history load failed and should retry on reopen.")
(defvar-local romacs-jabber-chat--wire-peer nil "Optional resource-qualified outbound wire JID for 1:1 DM buffers.")

;;; Keymaps & mode

(defvar-keymap romacs-jabber-chat-mode-map
  :doc "Keymap for `romacs-jabber-chat-mode'."
  "<remap> <self-insert-command>" #'romacs-jabber-chat-type
  "<remap> <yank>" #'romacs-jabber-chat-yank-to-composer
  "RET" #'romacs-jabber-chat-ret
  "M-n" #'romacs-jabber-chat-next-message
  "M-p" #'romacs-jabber-chat-prev-message
  "C-c C-j" #'romacs-jabber-chat-compose
  "C-c C-r" #'romacs-jabber-chat-reply
  "C-c ^" #'romacs-jabber-chat-goto-reply-target
  "C-c C-e" #'romacs-jabber-chat-edit
  "C-c +" #'romacs-jabber-chat-react
  "C-c C-d" #'romacs-jabber-chat-retract
  "C-c C-a" #'romacs-jabber-chat-upload
  "C-c C-t" #'romacs-jabber-thread-browse
  "C-c C-n" #'romacs-jabber-thread-start
  "C-c C-l" #'romacs-jabber-chat-load-older
  "C-c C-g" #'romacs-jabber-chat-sync-mam
  "C-c C-s" #'romacs-jabber-chat-search
  "C-c C-m" #'romacs-jabber-chat-muc-menu
  "C-c C-i" #'romacs-jabber-chat-info
  "C-c C-u" #'romacs-jabber-chat-copy-url
  "C-c C-x" #'romacs-jabber-chat-toggle-block
  "C-c C-k" #'romacs-jabber-chat-truncate-top
  "C-c =" #'romacs-jabber-chat-image-enlarge
  "C-c -" #'romacs-jabber-chat-image-shrink
  "C-c 0" #'romacs-jabber-chat-image-reset
  "C-c C-b" #'romacs-jabber
  "C-c }" #'romacs-jabber-next-unread
  "C-c {" #'romacs-jabber-prev-unread
  "C-c C-o" #'romacs-jabber-chat-menu)

(keymap-popup-annotate romacs-jabber-chat-mode-map
  romacs-jabber-chat-compose "Compose message"
  romacs-jabber-chat-reply "Reply to message"
  romacs-jabber-chat-goto-reply-target "Jump to reply target"
  romacs-jabber-chat-edit "Edit message"
  romacs-jabber-chat-react "React with emoji"
  romacs-jabber-chat-retract "Retract / moderate"
  romacs-jabber-chat-upload "Upload file"
  romacs-jabber-thread-browse "Browse threads"
  romacs-jabber-thread-start "New thread"
  romacs-jabber-chat-load-older "Load older history"
  romacs-jabber-chat-sync-mam "Sync server archive"
  romacs-jabber-chat-search "Search conversation"
  romacs-jabber-chat-muc-menu "Room actions"
  romacs-jabber-chat-info "Contact / room info"
  romacs-jabber-chat-copy-url "Copy URL at point"
  romacs-jabber-chat-toggle-block "Block / unblock peer"
  romacs-jabber-chat-truncate-top "Truncate top lines"
  romacs-jabber "Roster"
  romacs-jabber-next-unread "Next unread chat"
  romacs-jabber-prev-unread "Previous unread chat")

(define-derived-mode romacs-jabber-chat-mode fundamental-mode "Jabber-Chat"
  "Read-only text transcript mode for `romacs-jabber' 1-on-1, MUC, and thread chats.
\\{romacs-jabber-chat-mode-map}"
  (setq-local buffer-read-only t
              truncate-lines nil
              word-wrap t
              scroll-conservatively 101
              goto-address-url-face 'romacs-jabber-attachment
              header-line-format '(:eval (romacs-jabber-chat--header-line))
              romacs-jabber-chat--msg-index (make-hash-table :test #'eql)
              romacs-jabber-chat--entry-index (make-hash-table :test #'eql)
              romacs-jabber-chat--style-gens (make-hash-table :test #'eql)
              romacs-jabber-chat--styled-cache (make-hash-table :test #'eql)
              romacs-jabber-chat--live-updated (make-hash-table :test #'eql))
  (goto-address-mode 1)
  (add-hook 'kill-buffer-hook #'romacs-jabber-chat--on-kill nil t))

(defun romacs-jabber-chat-menu ()
  "Show the chat buffer actions popup."
  (interactive nil romacs-jabber-chat-mode)
  (keymap-popup romacs-jabber-chat-mode-map))

(defun romacs-jabber-chat--require-muc ()
  "Signal a `user-error' unless the current buffer is a MUC room."
  (unless (equal romacs-jabber-chat--type "groupchat")
    (user-error "Not a MUC room buffer")))

(defun romacs-jabber-chat-muc-menu ()
  "Show MUC room actions popup."
  (interactive nil romacs-jabber-chat-mode)
  (romacs-jabber-chat--require-muc)
  (keymap-popup romacs-jabber-muc-actions-map))

;;; Buffer lifecycle & lookup

(defun romacs-jabber-chat--norm-type (type)
  "Normalize message TYPE to buffer conversation class (\"groupchat\" or \"chat\")."
  (if (equal type "groupchat") "groupchat" "chat"))

(defun romacs-jabber-chat--buf-key (account peer &optional thread-id type)
  "Return canonical buffer registry key for ACCOUNT, PEER, THREAD-ID, and TYPE."
  (let ((conv-type (romacs-jabber-chat--norm-type type)))
    (if (and (stringp thread-id) (not (string-empty-p thread-id)))
        (list account peer conv-type thread-id)
      (list account peer conv-type))))

(defun romacs-jabber-chat--find-exact (account peer &optional thread-id type)
  "Return the exact registered live chat buffer for ACCOUNT, PEER, THREAD-ID, TYPE."
  (let* ((norm (and type (romacs-jabber-chat--norm-type type)))
         (buf (if norm
                  (or (gethash (romacs-jabber-chat--buf-key account peer thread-id norm)
                               romacs-jabber-chat--buffers)
                      (let ((legacy (gethash (if (and (stringp thread-id) (not (string-empty-p thread-id)))
                                                 (list account peer thread-id)
                                               (cons account peer))
                                             romacs-jabber-chat--buffers)))
                        (and (buffer-live-p legacy)
                             (equal (romacs-jabber-chat--norm-type
                                     (buffer-local-value 'romacs-jabber-chat--type legacy))
                                    norm)
                             legacy)))
                (or (gethash (romacs-jabber-chat--buf-key account peer thread-id "chat")
                             romacs-jabber-chat--buffers)
                    (gethash (romacs-jabber-chat--buf-key account peer thread-id "groupchat")
                             romacs-jabber-chat--buffers)
                    (gethash (if (and (stringp thread-id) (not (string-empty-p thread-id)))
                                 (list account peer thread-id)
                               (cons account peer))
                             romacs-jabber-chat--buffers)))))
    (if (buffer-live-p buf) buf nil)))

(defun romacs-jabber-chat--find-by-canonical-peer (account peer thread-id norm)
  "Return any live registered buffer matching canonical ACCOUNT/PEER/THREAD-ID/NORM."
  (catch 'found
    (maphash
     (lambda (_k b)
       (when (and (buffer-live-p b)
                  (not (buffer-local-value 'romacs-jabber-chat--pending-full-p b))
                  (equal (buffer-local-value 'romacs-jabber-chat--account b) account)
                  (equal (buffer-local-value 'romacs-jabber-chat--peer b) peer)
                  (equal (buffer-local-value 'romacs-jabber-chat--thread-id b) thread-id)
                  (or (null norm)
                      (equal (romacs-jabber-chat--norm-type (buffer-local-value 'romacs-jabber-chat--type b)) norm)))
         (throw 'found b)))
     romacs-jabber-chat--buffers)
    nil))

(defun romacs-jabber-chat-find-buffer (account peer &optional thread-id type)
  "Return the live chat buffer for ACCOUNT, PEER, THREAD-ID, and optional TYPE."
  (let ((norm (and type (romacs-jabber-chat--norm-type type))))
    (or (romacs-jabber-chat--find-exact account peer thread-id norm)
        (romacs-jabber-chat--find-by-canonical-peer account peer thread-id norm))))

(defun romacs-jabber-chat--known-room-p (account bare)
  "Return non-nil when BARE on ACCOUNT is a known MUC room or bookmark."
  (or (romacs-jabber-chat--find-exact account bare nil "groupchat")
      (and (boundp 'romacs-jabber-roster--data)
           (hash-table-p romacs-jabber-roster--data)
           (cl-some (lambda (key)
                      (cl-some (lambda (item)
                                 (and (hash-table-p item)
                                      (equal (gethash "account" item) account)
                                      (equal (gethash "jid" item) bare)))
                               (gethash key romacs-jabber-roster--data)))
                    '("rooms" "bookmarks")))))

(defun romacs-jabber-chat--filter-pending-events (peer)
  "Keep only queued live events in current buffer whose `peer' equals PEER."
  (setq romacs-jabber-chat--pending-live-events
        (cl-remove-if-not (lambda (ev) (equal (gethash "peer" (cdr ev)) peer))
                          romacs-jabber-chat--pending-live-events)))

(defun romacs-jabber-chat--rekey-peer (buf new-peer is-muc-pm &optional wire-peer)
  "Update BUF's canonical NEW-PEER after daemon resolution, keeping its open reg-key."
  (when (and (buffer-live-p buf) (stringp new-peer) (not (string-empty-p new-peer)))
    (with-current-buffer buf
      (setq romacs-jabber-chat--peer new-peer
            romacs-jabber-chat--pending-full-p nil
            romacs-jabber-chat--is-muc-pm (and is-muc-pm t)
            romacs-jabber-chat--wire-peer
            (if is-muc-pm nil (or wire-peer romacs-jabber-chat--wire-peer)))
      (when is-muc-pm
        (romacs-jabber-chat--filter-pending-events new-peer)))))

(defun romacs-jabber-chat--on-kill ()
  "Remove dying chat buffer from the registry."
  (when (and romacs-jabber-chat--account romacs-jabber-chat--peer)
    (let ((key (or romacs-jabber-chat--reg-key
                   (romacs-jabber-chat--buf-key romacs-jabber-chat--account
                                                romacs-jabber-chat--peer
                                                romacs-jabber-chat--thread-id
                                                romacs-jabber-chat--type))))
      (when (eq (gethash key romacs-jabber-chat--buffers) (current-buffer))
        (remhash key romacs-jabber-chat--buffers)))))

(defun romacs-jabber-chat--configure-bug-reference (peer)
  "Enable `bug-reference-mode' if PEER matches `romacs-jabber-bug-reference-alist'."
  (when-let* ((entry (cl-find-if (lambda (e) (string-match-p (car e) peer))
                                 romacs-jabber-bug-reference-alist)))
    (setq-local bug-reference-bug-regexp (nth 1 entry)
                bug-reference-url-format (nth 2 entry))
    (bug-reference-mode 1)))

(defun romacs-jabber-chat--resolve-open-target (account peer conv-type thread-id is-muc-pm)
  "Resolve open parameters for ACCOUNT/PEER/CONV-TYPE/THREAD-ID/IS-MUC-PM.
Every unresolved full JID keeps its own buffer until the daemon resolves it."
  (let* ((bare-peer (car (split-string peer "/")))
         (has-res (and (equal conv-type "chat") (string-match-p "/" peer)))
         (existing (romacs-jabber-chat--find-exact account peer thread-id conv-type))
         (existing-pm (and existing (buffer-local-value 'romacs-jabber-chat--is-muc-pm existing)))
         (known-room (and has-res (not is-muc-pm) (not existing-pm)
                          (romacs-jabber-chat--known-room-p account bare-peer)))
         (effective-pm (or is-muc-pm existing-pm (and known-room t))))
    (list :storage-peer peer
          :wire-peer nil
          :effective-pm (and effective-pm t)
          :pending-full (and has-res (not effective-pm) t)
          :existing existing)))

(defun romacs-jabber-chat--promote-to-pm (buf full-peer)
  "Promote BUF to a confirmed MUC PM targeting FULL-PEER and reload its PM history."
  (with-current-buffer buf
    (let* ((identity-changed (or (not romacs-jabber-chat--is-muc-pm)
                                 (not (equal romacs-jabber-chat--peer full-peer))))
           (needs-reload (or identity-changed
                             romacs-jabber-chat--pending-full-p
                             romacs-jabber-chat--load-failed-p)))
      (setq romacs-jabber-chat--peer full-peer
            romacs-jabber-chat--wire-peer nil
            romacs-jabber-chat--is-muc-pm t
            romacs-jabber-chat--pending-full-p nil)
      (romacs-jabber-chat--filter-pending-events full-peer)
      (when identity-changed
        (romacs-jabber-chat--set-messages nil)
        (romacs-jabber-chat--render-all buf nil t))
      (when needs-reload
        (romacs-jabber-chat--load-initial buf)
        t))))

(defun romacs-jabber-chat-open (account peer &optional type title thread-id thread-title is-muc-pm)
  "Open or switch to the chat buffer for ACCOUNT and PEER.
TYPE is \"chat\" or \"groupchat\".  Optional THREAD-ID scopes the buffer to an
XEP-0201 thread, and IS-MUC-PM marks a MUC occupant private-message buffer.
Unresolved full JIDs remain distinct until the daemon resolves MUC PM vs 1:1."
  (let* ((conv-type (romacs-jabber-chat--norm-type type))
         (info (romacs-jabber-chat--resolve-open-target account peer conv-type thread-id is-muc-pm))
         (storage-peer (plist-get info :storage-peer))
         (wire-peer (plist-get info :wire-peer))
         (effective-pm (plist-get info :effective-pm))
         (pending-full (plist-get info :pending-full))
         (existing (plist-get info :existing))
         (key (romacs-jabber-chat--buf-key account storage-peer thread-id conv-type))
         (base-name (format "*jabber:%s%s%s*"
                            (if (equal conv-type "groupchat") "#" "")
                            (or title storage-peer)
                            (if thread-id (format "/%s" (or thread-title thread-id)) "")))
         (buf (or existing (generate-new-buffer base-name))))
    (if existing
        (with-current-buffer existing
          (let ((reloaded nil))
            (cond
             ((equal conv-type "groupchat")
              (setq romacs-jabber-chat--wire-peer nil
                    romacs-jabber-chat--is-muc-pm nil
                    romacs-jabber-chat--pending-full-p nil))
             (effective-pm
              (setq reloaded (romacs-jabber-chat--promote-to-pm existing peer)))
             (wire-peer
              (setq romacs-jabber-chat--wire-peer wire-peer)))
            (when (and (not reloaded) romacs-jabber-chat--load-failed-p)
              (romacs-jabber-chat--load-initial existing))))
      (with-current-buffer buf
        (romacs-jabber-chat-mode)
        (setq romacs-jabber-chat--account account
              romacs-jabber-chat--peer storage-peer
              romacs-jabber-chat--wire-peer wire-peer
              romacs-jabber-chat--type conv-type
              romacs-jabber-chat--thread-id thread-id
              romacs-jabber-chat--thread-title thread-title
              romacs-jabber-chat--is-muc-pm effective-pm
              romacs-jabber-chat--pending-full-p pending-full
              romacs-jabber-chat--reg-key key
              romacs-jabber-chat--title (or title storage-peer))
        (puthash key buf romacs-jabber-chat--buffers)
        (romacs-jabber-chat--configure-bug-reference storage-peer)
        (romacs-jabber-chat--load-initial buf)))
    (pop-to-buffer-same-window buf)
    (romacs-jabber-chat--mark-read buf)
    buf))

(defun romacs-jabber-chat-participants (buffer)
  "Return list of participant nick strings for MUC BUFFER."
  (when (buffer-live-p buffer)
    (cl-loop for p in (buffer-local-value 'romacs-jabber-chat--participants buffer)
             for n = (gethash "nick" p)
             when (stringp n) collect n)))

;;; Span indexing, caching, and anchored rendering

(defun romacs-jabber-chat--span-bounds-near (pos)
  "Return (ID BEG . END) of the `romacs-jabber-msg-span' at POS in O(1), or nil."
  (let* ((p (cond
             ((and (< pos (point-max)) (get-text-property pos 'romacs-jabber-msg-span)) pos)
             ((and (> pos (point-min)) (get-text-property (1- pos) 'romacs-jabber-msg-span)) (1- pos))
             ((and (< pos (point-max)) (get-text-property pos 'romacs-jabber-msg-id))
              (let ((next (next-single-property-change pos 'romacs-jabber-msg-span)))
                (and next (eql (get-text-property next 'romacs-jabber-msg-span)
                               (get-text-property pos 'romacs-jabber-msg-id))
                     next)))
             (t nil))))
    (when p
      (let* ((id (get-text-property p 'romacs-jabber-msg-span))
             (beg (if (and (> p (point-min))
                           (eql (get-text-property (1- p) 'romacs-jabber-msg-span) id))
                      (or (previous-single-property-change p 'romacs-jabber-msg-span) (point-min))
                    p))
             (end (or (next-single-property-change p 'romacs-jabber-msg-span) (point-max))))
        (cons id (cons beg end))))))

(defun romacs-jabber-chat--set-messages (msgs)
  "Replace buffer message list MSGS and rebuild O(1) indexes, tail, and last-in ID."
  (setq romacs-jabber-chat--messages msgs
        romacs-jabber-chat--tail (last msgs)
        romacs-jabber-chat--last-in-id nil)
  (clrhash romacs-jabber-chat--msg-index)
  (clrhash romacs-jabber-chat--entry-index)
  (let ((prev-cell nil)
        (cell msgs))
    (while cell
      (let* ((m (car cell))
             (id (gethash "id" m)))
        (puthash id m romacs-jabber-chat--msg-index)
        (puthash id (vector cell prev-cell nil) romacs-jabber-chat--entry-index)
        (when (equal (gethash "direction" m) "in")
          (when-let* ((mid (romacs-jabber-chat--wire-id m)))
            (setq romacs-jabber-chat--last-in-id mid)))
        (setq prev-cell cell
              cell (cdr cell))))))

(defun romacs-jabber-chat--append-msg (msg)
  "Append MSG to `romacs-jabber-chat--messages' in O(1) time and return its entry."
  (let* ((cell (list msg))
         (prev-cell romacs-jabber-chat--tail)
         (entry (vector cell prev-cell nil)))
    (if romacs-jabber-chat--tail
        (progn
          (setcdr romacs-jabber-chat--tail cell)
          (setq romacs-jabber-chat--tail cell))
      (setq romacs-jabber-chat--messages cell
            romacs-jabber-chat--tail cell))
    (puthash (gethash "id" msg) msg romacs-jabber-chat--msg-index)
    (puthash (gethash "id" msg) entry romacs-jabber-chat--entry-index)
    (when (equal (gethash "direction" msg) "in")
      (when-let* ((mid (romacs-jabber-chat--wire-id msg)))
        (setq romacs-jabber-chat--last-in-id mid)))
    entry))

(defun romacs-jabber-chat--bump-style-gen (id)
  "Increment and return the persistent style generation counter for message ID."
  (let ((next (1+ (gethash id romacs-jabber-chat--style-gens 0))))
    (puthash id next romacs-jabber-chat--style-gens)
    next))

(defun romacs-jabber-chat--cache-put (id raw-body styled)
  "Store (RAW-BODY . STYLED) in `romacs-jabber-chat--styled-cache' for ID."
  (puthash id (cons (or raw-body "") styled) romacs-jabber-chat--styled-cache))

(defun romacs-jabber-chat--cache-get (msg)
  "Return cached styled body for MSG only when it matches MSG's exact raw body."
  (when-let* ((hit (gethash (gethash "id" msg) romacs-jabber-chat--styled-cache))
              ((consp hit))
              ((equal (car hit) (or (gethash "body" msg) ""))))
    (cdr hit)))

(defun romacs-jabber-chat--merge-styled-cache (styled-map &optional msgs)
  "Merge STYLED-MAP into `romacs-jabber-chat--styled-cache', never overwriting fresher bodies."
  (when (hash-table-p styled-map)
    (let ((by-id (make-hash-table :test #'eql)))
      (dolist (m (or msgs romacs-jabber-chat--messages))
        (puthash (gethash "id" m) m by-id))
      (maphash
       (lambda (id val)
         (when-let* ((src (gethash id by-id)))
           (let ((live (gethash id romacs-jabber-chat--msg-index))
                 (src-body (or (gethash "body" src) "")))
             (when (or (null live)
                       (equal src-body (or (gethash "body" live) "")))
               (romacs-jabber-chat--cache-put id src-body val)))))
       styled-map))))

(defun romacs-jabber-chat--at-end-p (&optional _win)
  "Non-nil only when point is already on (or after) the last message."
  (if-let* ((last-msg (car romacs-jabber-chat--tail))
            (entry (gethash (gethash "id" last-msg) romacs-jabber-chat--entry-index))
            (mk (aref entry 2))
            (last-beg (and (markerp mk) (marker-position mk))))
      (>= (point) last-beg)
    t))

(defun romacs-jabber-chat--goto-last-message (win)
  "Place point on the last message line and sync WIN."
  (let ((end (if (markerp romacs-jabber-chat--end-marker)
                 (marker-position romacs-jabber-chat--end-marker)
               (point-max))))
    (goto-char end)
    (skip-chars-backward "\n")
    (beginning-of-line)
    (when (window-live-p win)
      (set-window-point win (point)))))

(defun romacs-jabber-chat--pos-anchor (pos)
  "Return (MSG-ID . OFFSET) describing POS relative to its message start, or nil."
  (when-let* ((id (get-text-property pos 'romacs-jabber-msg-id))
              (beg (if (and (> pos (point-min))
                            (eql (get-text-property (1- pos) 'romacs-jabber-msg-id) id))
                       (or (previous-single-property-change pos 'romacs-jabber-msg-id) (point-min))
                     pos)))
    (cons id (max 0 (- pos beg)))))

(defun romacs-jabber-chat--resolve-anchor (anchor)
  "Resolve ANCHOR (MSG-ID . OFFSET) to a live buffer position, or nil."
  (when-let* ((anchor)
              (entry (gethash (car anchor) romacs-jabber-chat--entry-index))
              (mk (aref entry 2))
              (beg (and (markerp mk) (marker-position mk))))
    (min (point-max) (+ beg (cdr anchor)))))

(defun romacs-jabber-chat--render-all (buf styled-map &optional scroll-bottom)
  "Render BUF's `romacs-jabber-chat--messages' using STYLED-MAP, preserving point and scroll."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (romacs-jabber-chat--merge-styled-cache styled-map)
      (let* ((win (get-buffer-window buf t))
             (pt-anchor (romacs-jabber-chat--pos-anchor (point)))
             (win-anchor (and (window-live-p win)
                              (romacs-jabber-chat--pos-anchor (window-start win))))
             (at-end (or scroll-bottom (and (null pt-anchor) (romacs-jabber-chat--at-end-p win))))
             (prev nil))
        (with-silent-modifications
          (let ((inhibit-read-only t))
            (cl-incf romacs-jabber-media--generation)
            (remove-overlays (point-min) (point-max) 'romacs-jabber-media t)
            (when (hash-table-p romacs-jabber-media--previewed-urls)
              (clrhash romacs-jabber-media--previewed-urls))
            (erase-buffer)
            (when romacs-jabber-chat--has-more
              (insert (propertize "··· earlier history ···\n\n" 'face 'romacs-jabber-muted)))
            (if (null romacs-jabber-chat--messages)
                (progn
                  (insert (propertize "\nNo messages yet." 'face 'romacs-jabber-muted))
                  (setq romacs-jabber-chat--end-marker (point-marker)))
              (dolist (m romacs-jabber-chat--messages)
                (let* ((id (gethash "id" m))
                       (beg (point-marker))
                       (entry (gethash id romacs-jabber-chat--entry-index))
                       (styled (or (romacs-jabber-chat--cache-get m)
                                   (let ((s (romacs-jabber-look-style-body (or (gethash "body" m) "") t)))
                                     (romacs-jabber-chat--cache-put id (gethash "body" m) s)
                                     s))))
                  (when entry (aset entry 2 beg))
                  (insert (romacs-jabber-chat--format-message m styled prev))
                  (romacs-jabber-media-hydrate-message buf m)
                  (setq prev m)))
              (setq romacs-jabber-chat--end-marker (point-marker))
              (insert "\n\n\n"))))
        (cond
         (at-end (romacs-jabber-chat--goto-last-message win))
         (pt-anchor
          (when-let* ((pos (romacs-jabber-chat--resolve-anchor pt-anchor)))
            (goto-char pos))
          (when (and (window-live-p win) win-anchor)
            (when-let* ((wpos (romacs-jabber-chat--resolve-anchor win-anchor)))
              (set-window-start win wpos t)))))))))

;;; Async loading & live updates

(defun romacs-jabber-chat--merge-loaded-messages (loaded existing &optional load-gen)
  "Combine LOADED page with EXISTING messages in exact chronological (timestamp, id) order.
Fresh LOADED rows replace stale EXISTING copies unless EXISTING received a live
update at or after LOAD-GEN."
  (let ((by-id (make-hash-table :test #'eql))
        (live-tbl (and (hash-table-p romacs-jabber-chat--live-updated)
                       romacs-jabber-chat--live-updated))
        (out nil))
    (dolist (m existing) (puthash (gethash "id" m) m by-id))
    (dolist (m loaded)
      (let* ((id (gethash "id" m))
             (updated-gen (and live-tbl (gethash id live-tbl))))
        (unless (and load-gen updated-gen (>= updated-gen load-gen) (gethash id by-id))
          (puthash id m by-id)
          (when (hash-table-p romacs-jabber-chat--style-gens)
            (romacs-jabber-chat--bump-style-gen id)))))
    (maphash (lambda (_id m) (push m out)) by-id)
    (sort out (lambda (a b)
                (let ((ta (or (gethash "timestamp" a) 0))
                      (tb (or (gethash "timestamp" b) 0)))
                  (if (/= ta tb) (< ta tb) (< (or (gethash "id" a) 0) (or (gethash "id" b) 0))))))))

(defun romacs-jabber-chat--replay-pending-events (buf events)
  "Apply queued EVENTS matching BUF's resolved canonical peer in order."
  (let ((canon (buffer-local-value 'romacs-jabber-chat--peer buf)))
    (dolist (ev events)
      (let ((kind (car ev))
            (msg (cdr ev)))
        (when (equal (gethash "peer" msg) canon)
          (pcase kind
            ('received (romacs-jabber-chat--deliver-message-to-buf buf msg))
            ('updated (romacs-jabber-chat--deliver-update-to-buf buf msg))))))))

(defun romacs-jabber-chat--apply-loaded-page (buf gen msgs has-more preserve-position)
  "Style and render LOADED page MSGS into BUF if GEN is still current."
  (romacs-jabber-worker-style-batch
   msgs
   (lambda (styled-map)
     (when (and (buffer-live-p buf)
                (= gen (buffer-local-value 'romacs-jabber-chat--generation buf)))
       (let ((stay-bottom nil)
             (queued nil))
         (with-current-buffer buf
           (setq stay-bottom (or (not preserve-position)
                                 (romacs-jabber-chat--at-end-p (get-buffer-window buf t)))
                 romacs-jabber-chat--has-more has-more)
           (romacs-jabber-chat--merge-styled-cache styled-map msgs)
           (romacs-jabber-chat--set-messages
            (romacs-jabber-chat--merge-loaded-messages msgs romacs-jabber-chat--messages gen)))
         (romacs-jabber-chat--render-all buf nil stay-bottom)
         (setq queued (with-current-buffer buf
                        (setq romacs-jabber-chat--loading-p nil)
                        (prog1 (nreverse romacs-jabber-chat--pending-live-events)
                          (setq romacs-jabber-chat--pending-live-events nil))))
         (when queued
           (romacs-jabber-chat--replay-pending-events buf queued)))
       (unless preserve-position
         (romacs-jabber-chat--mark-read buf))))))

(defun romacs-jabber-chat--load-participants (buf acc peer)
  "Fetch MUC participant roster and subject for BUF."
  (romacs-jabber-rpc-request
   "muc.participants" (romacs-jabber-rpc-object "account" acc "room" peer)
   (lambda (res err)
     (cond
      (err (message "Failed to load room participants: %s" (romacs-jabber-rpc-error-message err)))
      ((and res (buffer-live-p buf))
       (with-current-buffer buf
         (setq romacs-jabber-chat--participants (gethash "participants" res)
               romacs-jabber-chat--subject (gethash "subject" res))
         (force-mode-line-update)))))))

(defun romacs-jabber-chat--load-initial (buf &optional preserve-position)
  "Load message page for BUF asynchronously, styling via worker VM."
  (with-current-buffer buf
    (setq romacs-jabber-chat--loading-p t
          romacs-jabber-chat--load-failed-p nil)
    (let ((gen (cl-incf romacs-jabber-chat--generation))
          (acc romacs-jabber-chat--account)
          (peer (or romacs-jabber-chat--wire-peer romacs-jabber-chat--peer))
          (tid romacs-jabber-chat--thread-id)
          (is-muc (equal romacs-jabber-chat--type "groupchat"))
          (is-pm romacs-jabber-chat--is-muc-pm)
          (limit (if preserve-position
                     (max romacs-jabber-backlog-number (+ (length romacs-jabber-chat--messages) 50))
                   romacs-jabber-backlog-number)))
      (romacs-jabber-rpc-request
       "messages.list"
       (romacs-jabber-rpc-object
        "account" acc "peer" peer "limit" limit
        "thread_id" (or tid :omit)
        "is_muc_pm" (if is-pm t :omit))
       (lambda (res err)
         (cond
          (err
           (when (and (buffer-live-p buf)
                      (= gen (buffer-local-value 'romacs-jabber-chat--generation buf)))
             (with-current-buffer buf
               (setq romacs-jabber-chat--loading-p nil
                     romacs-jabber-chat--load-failed-p t
                     romacs-jabber-chat--pending-live-events nil)))
           (message "Failed to load messages for %s: %s" peer (romacs-jabber-rpc-error-message err)))
          ((and res (buffer-live-p buf)
                (= gen (buffer-local-value 'romacs-jabber-chat--generation buf)))
           (let ((res-peer (gethash "peer" res)))
             (cond
              ((and (buffer-local-value 'romacs-jabber-chat--is-muc-pm buf)
                    (stringp res-peer)
                    (not (equal res-peer (buffer-local-value 'romacs-jabber-chat--peer buf))))
               (romacs-jabber-chat--load-initial buf preserve-position))
              (t
               (when (and res-peer (buffer-local-value 'romacs-jabber-chat--pending-full-p buf))
                 (if (eq (gethash "is_muc_pm" res) t)
                     (romacs-jabber-chat--rekey-peer buf res-peer t)
                   (romacs-jabber-chat--rekey-peer buf res-peer nil peer)))
               (romacs-jabber-chat--apply-loaded-page
                buf gen (gethash "messages" res) (eq (gethash "has_more" res) t) preserve-position))))))))
      (when (and is-muc (not preserve-position))
        (romacs-jabber-chat--load-participants buf acc peer)))))

(defun romacs-jabber-chat--mark-read (buf)
  "Mark BUF's conversation read on the daemon and send displayed chat marker."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (romacs-jabber-rpc-request
       "messages.mark_read"
       (romacs-jabber-rpc-object
        "account" romacs-jabber-chat--account
        "peer" (or romacs-jabber-chat--wire-peer romacs-jabber-chat--peer)
        "type" romacs-jabber-chat--type
        "is_muc_pm" (if romacs-jabber-chat--is-muc-pm t :omit)
        "message_id" (or romacs-jabber-chat--last-in-id :omit))))))

(defun romacs-jabber-chat--msg-before-p (a b)
  "Return non-nil when message A sorts chronologically before B by (timestamp, id)."
  (let ((ta (or (gethash "timestamp" a) 0))
        (tb (or (gethash "timestamp" b) 0)))
    (or (< ta tb)
        (and (= ta tb) (< (or (gethash "id" a) 0) (or (gethash "id" b) 0))))))

(defun romacs-jabber-chat--insert-live-message (buf msg styled &optional cache-p)
  "Insert live MSG with STYLED text into BUF, keeping chronological (timestamp, id) order."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (let ((id (gethash "id" msg)))
        (unless (gethash id romacs-jabber-chat--msg-index)
          (let ((prev (car romacs-jabber-chat--tail)))
            (if (and prev (romacs-jabber-chat--msg-before-p msg prev))
                (progn
                  (when cache-p
                    (romacs-jabber-chat--cache-put id (gethash "body" msg) styled))
                  (romacs-jabber-chat--set-messages
                   (romacs-jabber-chat--merge-loaded-messages (list msg) romacs-jabber-chat--messages))
                  (romacs-jabber-chat--render-all buf nil nil)
                  (romacs-jabber-media-hydrate-message buf msg)
                  (gethash id romacs-jabber-chat--entry-index))
              (let* ((win (get-buffer-window buf t))
                     (end-pos (if (markerp romacs-jabber-chat--end-marker)
                                  (marker-position romacs-jabber-chat--end-marker)
                                (point-max)))
                     (at-end (romacs-jabber-chat--at-end-p win))
                     (entry (romacs-jabber-chat--append-msg msg))
                     (formatted (romacs-jabber-chat--format-message msg styled prev)))
                (when cache-p
                  (romacs-jabber-chat--cache-put id (gethash "body" msg) styled))
                (setq romacs-jabber-chat--typing nil
                      romacs-jabber-chat--rtt-text nil)
                (with-silent-modifications
                  (let ((inhibit-read-only t))
                    (save-excursion
                      (if (null prev)
                          (progn
                            (erase-buffer)
                            (aset entry 2 (point-marker))
                            (insert formatted)
                            (setq romacs-jabber-chat--end-marker (point-marker))
                            (insert "\n\n\n"))
                        (goto-char end-pos)
                        (aset entry 2 (point-marker))
                        (insert formatted)
                        (if (markerp romacs-jabber-chat--end-marker)
                            (set-marker romacs-jabber-chat--end-marker (point))
                          (setq romacs-jabber-chat--end-marker (point-marker)))))))
                (romacs-jabber-media-hydrate-message buf msg)
                (when at-end
                  (romacs-jabber-chat--goto-last-message win))
                (when (eq (window-buffer (selected-window)) buf)
                  (romacs-jabber-chat--mark-read buf))
                entry))))))))

(defun romacs-jabber-chat--target-buffers (acc peer &optional thread-id type)
  "Return all live buffers matching ACCOUNT, PEER, optional THREAD-ID, and TYPE."
  (let* ((norm (and type (romacs-jabber-chat--norm-type type)))
         (out nil))
    (dolist (tid (if thread-id (list nil thread-id) (list nil)))
      (when-let* ((b (romacs-jabber-chat-find-buffer acc peer tid norm)))
        (cl-pushnew b out :test #'eq)))
    (maphash
     (lambda (_k b)
       (when (and (buffer-live-p b)
                  (equal (buffer-local-value 'romacs-jabber-chat--account b) acc)
                  (equal (buffer-local-value 'romacs-jabber-chat--peer b) peer)
                  (or (null norm)
                      (equal (romacs-jabber-chat--norm-type (buffer-local-value 'romacs-jabber-chat--type b)) norm))
                  (let ((btid (buffer-local-value 'romacs-jabber-chat--thread-id b)))
                    (or (null btid) (and thread-id (equal btid thread-id)))))
         (cl-pushnew b out :test #'eq)))
     romacs-jabber-chat--buffers)
    (nreverse out)))

(defun romacs-jabber-chat--stash-pending-event (kind msg delivered)
  "Queue bare-peer KIND/MSG onto pending full-JID buffers not in DELIVERED."
  (let ((acc (gethash "account" msg))
        (peer (gethash "peer" msg))
        (tid (gethash "thread_id" msg))
        (norm (romacs-jabber-chat--norm-type (gethash "type" msg))))
    (when (and (equal norm "chat") (stringp peer) (not (string-match-p "/" peer)))
      (maphash
       (lambda (_k b)
         (when (and (buffer-live-p b)
                    (not (memq b delivered))
                    (buffer-local-value 'romacs-jabber-chat--pending-full-p b)
                    (equal (buffer-local-value 'romacs-jabber-chat--account b) acc)
                    (equal (buffer-local-value 'romacs-jabber-chat--type b) "chat")
                    (equal (car (split-string (or (buffer-local-value 'romacs-jabber-chat--peer b) "") "/")) peer)
                    (let ((btid (buffer-local-value 'romacs-jabber-chat--thread-id b)))
                      (or (null btid) (and tid (equal btid tid)))))
           (with-current-buffer b
             (push (cons kind msg) romacs-jabber-chat--pending-live-events))))
       romacs-jabber-chat--buffers))))

(defun romacs-jabber-chat--deliver-message-to-buf (buf msg)
  "Insert live MSG into single BUF, offloading heavy styling to a worker VM."
  (let ((id (gethash "id" msg)))
    (unless (gethash id (buffer-local-value 'romacs-jabber-chat--msg-index buf))
      (if (romacs-jabber-worker-heavy-p msg)
          (when (romacs-jabber-chat--insert-live-message buf msg (or (gethash "body" msg) "") nil)
            (let ((gen (with-current-buffer buf (romacs-jabber-chat--bump-style-gen id))))
              (romacs-jabber-worker-style-one
               msg (lambda (styled)
                     (when (buffer-live-p buf)
                       (with-current-buffer buf
                         (when (eql (gethash id romacs-jabber-chat--style-gens) gen)
                           (when-let* ((cur (gethash id romacs-jabber-chat--msg-index)))
                             (romacs-jabber-chat--apply-live-update buf cur styled nil t)))))))))
        (romacs-jabber-chat--insert-live-message
         buf msg (romacs-jabber-look-style-body (or (gethash "body" msg) "") t) t)))))

(defun romacs-jabber-chat-handle-message (msg)
  "Append live MSG in exact arrival order in O(1), offloading heavy styling to a worker VM."
  (let ((bufs (romacs-jabber-chat--target-buffers
               (gethash "account" msg) (gethash "peer" msg) (gethash "thread_id" msg) (gethash "type" msg))))
    (dolist (buf bufs)
      (romacs-jabber-chat--deliver-message-to-buf buf msg))
    (romacs-jabber-chat--stash-pending-event 'received msg bufs)))

(defun romacs-jabber-chat--replace-span (buf cell beg-mk beg formatted)
  "Replace message span at BEG in BUF with FORMATTED, preserving markers, point, and window-start."
  (let* ((end (or (next-single-property-change beg 'romacs-jabber-msg-id) (point-max)))
         (win (get-buffer-window buf t))
         (pt-before (point))
         (pt-in-span (and (>= pt-before beg) (< pt-before end)))
         (pt-offset (- pt-before beg))
         (ws-before (and win (window-start win)))
         (ws-in-span (and ws-before (>= ws-before beg) (< ws-before end)))
         (ws-offset (and ws-before (- ws-before beg)))
         (new-end nil))
    (with-silent-modifications
      (let ((inhibit-read-only t))
        (save-excursion
          (goto-char beg)
          (delete-region beg end)
          (set-marker beg-mk beg)
          (insert formatted)
          (setq new-end (point))
          (romacs-jabber-chat--sync-next-marker cell new-end))))
    (when (and pt-in-span new-end)
      (let ((restored (min (max beg (+ beg pt-offset)) (max beg (1- new-end)))))
        (goto-char restored)
        (when win (set-window-point win restored))))
    (when (and ws-in-span win new-end)
      (set-window-start win (min (max beg (+ beg ws-offset)) (max beg (1- new-end))) t))))

(defun romacs-jabber-chat--sync-next-marker (cell new-end)
  "Keep end-marker or next message's start marker pinned at NEW-END after replacing CELL."
  (if (eq cell romacs-jabber-chat--tail)
      (if (markerp romacs-jabber-chat--end-marker)
          (set-marker romacs-jabber-chat--end-marker new-end)
        (setq romacs-jabber-chat--end-marker (copy-marker new-end)))
    (when-let* ((next-msg (cadr cell))
                (next-entry (gethash (gethash "id" next-msg) romacs-jabber-chat--entry-index)))
      (if (markerp (aref next-entry 2))
          (set-marker (aref next-entry 2) new-end)
        (aset next-entry 2 (copy-marker new-end))))))

(defun romacs-jabber-chat--resync-following-msg (buf next-msg)
  "Re-render NEXT-MSG in BUF after preceding block-gap change."
  (let* ((cached (romacs-jabber-chat--cache-get next-msg))
         (heavy-miss (and (null cached) (romacs-jabber-worker-heavy-p next-msg)))
         (next-styled (cond
                       (cached cached)
                       (heavy-miss (or (gethash "body" next-msg) ""))
                       (t (romacs-jabber-look-style-body (or (gethash "body" next-msg) "") t)))))
    (romacs-jabber-chat--apply-live-update
     buf next-msg next-styled nil (if heavy-miss 'skip t))))

(defun romacs-jabber-chat--apply-live-update (buf msg styled &optional force-gap-sync cache-p)
  "Replace an existing message's buffer region in BUF in O(1), keeping subsequent markers exact."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (when-let* ((id (gethash "id" msg))
                  (entry (gethash id romacs-jabber-chat--entry-index)))
        (let* ((cell (aref entry 0))
               (old-msg (car cell))
               (prev-cell (aref entry 1))
               (beg-mk (aref entry 2))
               (beg (and (markerp beg-mk) (marker-position beg-mk)))
               (prev (and prev-cell (car prev-cell)))
               (block-changed (or force-gap-sync
                                  (not (eq (not (romacs-jabber-chat--msg-has-block-p old-msg))
                                           (not (romacs-jabber-chat--msg-has-block-p msg)))))))
          (setcar cell msg)
          (puthash id msg romacs-jabber-chat--msg-index)
          (unless (eq cache-p 'skip)
            (romacs-jabber-chat--cache-put id (gethash "body" msg) styled))
          (when (and beg (eql (get-text-property beg 'romacs-jabber-msg-id) id))
            (romacs-jabber-chat--replace-span
             buf cell beg-mk beg (romacs-jabber-chat--format-message msg styled prev))
            (romacs-jabber-media-reconcile-message buf msg)
            (when (and block-changed (cadr cell))
              (romacs-jabber-chat--resync-following-msg buf (cadr cell)))))))))

(defun romacs-jabber-chat--deliver-update-to-buf (buf msg)
  "Replace an existing message's buffer region in single BUF in O(1).
If BUF has not yet rendered the initial history page, queue MSG for replay."
  (when-let* ((id (gethash "id" msg)))
    (let ((entry (gethash id (buffer-local-value 'romacs-jabber-chat--entry-index buf))))
      (if (null entry)
          (when (buffer-local-value 'romacs-jabber-chat--loading-p buf)
            (with-current-buffer buf
              (push (cons 'updated msg) romacs-jabber-chat--pending-live-events)))
        (let* ((old-msg (car (aref entry 0)))
               (gap-changed (not (eq (not (romacs-jabber-chat--msg-has-block-p old-msg))
                                     (not (romacs-jabber-chat--msg-has-block-p msg)))))
               (gen (with-current-buffer buf
                      (setcar (aref entry 0) msg)
                      (puthash id msg romacs-jabber-chat--msg-index)
                      (when (hash-table-p romacs-jabber-chat--live-updated)
                        (puthash id romacs-jabber-chat--generation romacs-jabber-chat--live-updated))
                      (romacs-jabber-chat--bump-style-gen id))))
          (if (romacs-jabber-worker-heavy-p msg)
              (let ((orig-body (or (gethash "body" msg) "")))
                (romacs-jabber-worker-style-one
                 msg (lambda (styled)
                       (when (buffer-live-p buf)
                         (with-current-buffer buf
                           (when-let* (((eql (gethash id romacs-jabber-chat--style-gens) gen))
                                       (cur (gethash id romacs-jabber-chat--msg-index))
                                       ((equal (or (gethash "body" cur) "") orig-body)))
                             (romacs-jabber-chat--apply-live-update buf cur styled gap-changed t)))))))
            (romacs-jabber-chat--apply-live-update
             buf msg (romacs-jabber-look-style-body (or (gethash "body" msg) "") t) gap-changed t)))))))

(defun romacs-jabber-chat-handle-update (msg)
  "Replace an existing message's buffer region in O(1)."
  (let ((bufs (romacs-jabber-chat--target-buffers
               (gethash "account" msg) (gethash "peer" msg) (gethash "thread_id" msg) (gethash "type" msg))))
    (dolist (buf bufs)
      (romacs-jabber-chat--deliver-update-to-buf buf msg))
    (romacs-jabber-chat--stash-pending-event 'updated msg bufs)))

(defun romacs-jabber-chat-handle-event (method params)
  "Route daemon push event METHOD with PARAMS to open chat buffers."
  (pcase method
    ("message.received"
     (when-let* ((msg (gethash "message" params)))
       (romacs-jabber-chat-handle-message msg)))
    ("message.updated"
     (when-let* ((msg (gethash "message" params)))
       (romacs-jabber-chat-handle-update msg)))
    ("presence.changed"
     (dolist (buf (romacs-jabber-chat--target-buffers
                   (gethash "account" params) (gethash "bare_jid" params) nil "chat"))
       (with-current-buffer buf
         (setq romacs-jabber-chat--show (gethash "show" params)
               romacs-jabber-chat--status (gethash "status" params))
         (force-mode-line-update))))
    ("chatstate.changed"
     (dolist (buf (romacs-jabber-chat--target-buffers
                   (gethash "account" params) (gethash "peer" params) (gethash "thread_id" params) (gethash "type" params)))
       (with-current-buffer buf
         (setq romacs-jabber-chat--typing
               (when (equal (gethash "state" params) "composing")
                 (or (gethash "nick" params) romacs-jabber-chat--title "peer")))
         (force-mode-line-update))))
    ("rtt.updated"
     (dolist (buf (romacs-jabber-chat--target-buffers
                   (gethash "account" params) (gethash "peer" params) nil "chat"))
       (with-current-buffer buf
         (setq romacs-jabber-chat--rtt-text (gethash "text" params))
         (force-mode-line-update))))
    ("muc.state"
     (dolist (buf (romacs-jabber-chat--target-buffers
                   (gethash "account" params) (gethash "room" params) nil "groupchat"))
       (with-current-buffer buf
         (setq romacs-jabber-chat--participants (gethash "participants" params)
               romacs-jabber-chat--subject (gethash "subject" params))
         (force-mode-line-update))))
    ("mam.progress"
     (when-let* ((peer (gethash "peer" params)))
       (dolist (buf (romacs-jabber-chat--target-buffers (gethash "account" params) peer))
         (with-current-buffer buf
           (setq romacs-jabber-chat--mam-syncing (not (eq (gethash "done" params) t)))
           (force-mode-line-update)
           (when (eq (gethash "done" params) t)
             (romacs-jabber-chat--load-initial buf t))))))))

;;; Interactive commands

(defun romacs-jabber-chat--msg-id-at-point ()
  "Return the message `id' at point (or just before at end-of-buffer), or nil."
  (or (get-text-property (point) 'romacs-jabber-msg-id)
      (and (> (point) (point-min))
           (get-text-property (1- (point)) 'romacs-jabber-msg-id))))

(defun romacs-jabber-chat--message-at-point ()
  "Return the message hash table at point (or just before at end-of-buffer)."
  (or (when-let* ((id (romacs-jabber-chat--msg-id-at-point)))
        (gethash id romacs-jabber-chat--msg-index))
      (user-error "No message at point")))

(defun romacs-jabber-chat--wire-id (msg)
  "Return the XMPP target ID for MSG: `server_id' in MUC, `origin_id'/`stanza_id' in 1:1."
  (if (equal (or (gethash "type" msg) romacs-jabber-chat--type) "groupchat")
      (or (gethash "server_id" msg) (gethash "origin_id" msg) (gethash "stanza_id" msg))
    (or (gethash "origin_id" msg) (gethash "stanza_id" msg) (gethash "server_id" msg))))

(defun romacs-jabber-chat-send (buf text &optional context on-result)
  "Send TEXT from BUF using CONTEXT (`:mode' send, reply, or edit)."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (let ((tid (or (plist-get context :thread-id) romacs-jabber-chat--thread-id))
            (target-peer (if (and (equal romacs-jabber-chat--type "chat")
                                  (not romacs-jabber-chat--is-muc-pm)
                                  romacs-jabber-chat--wire-peer)
                             romacs-jabber-chat--wire-peer
                           romacs-jabber-chat--peer)))
        (pcase (plist-get context :mode)
          ('edit
           (romacs-jabber-rpc-request
            "messages.correct"
            (romacs-jabber-rpc-object
             "account" romacs-jabber-chat--account
             "peer" target-peer
             "type" romacs-jabber-chat--type
             "is_muc_pm" (if romacs-jabber-chat--is-muc-pm t :omit)
             "replace_id" (plist-get context :id)
             "thread_id" (or tid :omit)
             "reply_to_id" (or (plist-get context :reply-to-id) :omit)
             "reply_to_jid" (or (plist-get context :reply-to-jid) :omit)
             "body" text)
            on-result))
          (_
           (romacs-jabber-rpc-request
            "messages.send"
            (romacs-jabber-rpc-object
             "account" romacs-jabber-chat--account
             "peer" target-peer
             "type" romacs-jabber-chat--type
             "is_muc_pm" (if romacs-jabber-chat--is-muc-pm t :omit)
             "body" text
             "thread_id" (or tid :omit)
             "reply_to_id" (or (plist-get context :id) :omit)
             "reply_to_jid" (or (plist-get context :jid) :omit)
             "oob_url" (or (plist-get context :oob-url) :omit))
            on-result)))))))

(defun romacs-jabber-chat-compose ()
  "Open the floating glass composer to send a message."
  (interactive nil romacs-jabber-chat-mode)
  (romacs-jabber-composer-open (current-buffer) '(:mode send)))

(defun romacs-jabber-chat-ret ()
  "Follow a URL at point if present, otherwise open the floating composer."
  (interactive nil romacs-jabber-chat-mode)
  (if (thing-at-point 'url)
      (goto-address-at-point)
    (romacs-jabber-chat-compose)))

(defun romacs-jabber-chat-type (n)
  "Open the floating composer and insert the typed character N times."
  (interactive "p" romacs-jabber-chat-mode)
  (romacs-jabber-composer-type
   (current-buffer)
   (and (characterp last-command-event) (make-string n last-command-event))
   (selected-window)))

(defun romacs-jabber-chat-yank-to-composer (&optional arg)
  "Open the floating composer and yank into it."
  (interactive "P" romacs-jabber-chat-mode)
  (let ((chat (current-buffer)))
    (romacs-jabber-composer-open chat '(:restore t) nil (selected-window))
    (when-let* ((comp (buffer-local-value 'romacs-jabber-composer--buffer chat))
                ((buffer-live-p comp)))
      (with-current-buffer comp
        (goto-char (point-max))
        (yank arg)))))

(defun romacs-jabber-chat--rpc-callback (action &optional on-error)
  "Return an RPC callback reporting failures for ACTION and running ON-ERROR."
  (lambda (_res err)
    (when err
      (message "%s failed: %s" action (romacs-jabber-rpc-error-message err))
      (when on-error (funcall on-error)))))

(require 'romacs-jabber-chat-commands)

(provide 'romacs-jabber-chat)
;;; romacs-jabber-chat.el ends here
