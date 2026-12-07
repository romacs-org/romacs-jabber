;;; romacs-jabber-chat.el --- Pure read-only chat & MUC buffers  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Author: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Pure read-only XMPP 1-on-1 and MUC chat transcript buffers modelled on
;; Romacs's native `romacs-agent-log-mode': flush-left text buffer with natural
;; word-wrap, floating glass composer (`romacs-jabber-composer') activated by
;; typing or yanking, worker-VM batch styling, and C-c C-o popup menu.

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

(declare-function romacs-jabber "romacs-jabber" ())
(declare-function romacs-jabber-search "romacs-jabber-search" (query &optional account peer))
(declare-function romacs-jabber-next-unread "romacs-jabber" ())
(declare-function romacs-jabber-prev-unread "romacs-jabber" ())

(defvar romacs-jabber-backlog-number 100
  "Number of messages loaded initially when opening a chat buffer.")

(defvar romacs-jabber-bug-reference-alist nil
  "Alist of (PEER-REGEXP BUG-REGEXP URL-FORMAT) enabling `bug-reference-mode'.")

(defvar romacs-jabber-chat--buffers (make-hash-table :test #'equal)
  "Registry mapping (ACCOUNT . PEER) to live chat buffers.")

(defvar-local romacs-jabber-chat--account nil "Own bare JID for this chat buffer.")
(defvar-local romacs-jabber-chat--peer nil "Peer bare JID or MUC room JID.")
(defvar-local romacs-jabber-chat--type "chat" "Conversation type: \"chat\" or \"groupchat\".")
(defvar-local romacs-jabber-chat--title nil "Display name or peer JID.")
(defvar-local romacs-jabber-chat--show "offline" "Current peer presence show.")
(defvar-local romacs-jabber-chat--status nil "Current peer presence status text.")
(defvar-local romacs-jabber-chat--subject nil "Current MUC room subject.")
(defvar-local romacs-jabber-chat--participants nil "List of MUC participant hash tables.")
(defvar-local romacs-jabber-chat--typing nil "Currently typing nick/label, or nil.")
(defvar-local romacs-jabber-chat--mam-syncing nil "Non-nil while MAM catch-up is active.")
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
  "C-c C-e" #'romacs-jabber-chat-edit
  "C-c +" #'romacs-jabber-chat-react
  "C-c C-d" #'romacs-jabber-chat-retract
  "C-c C-a" #'romacs-jabber-chat-upload
  "C-c C-l" #'romacs-jabber-chat-load-older
  "C-c C-g" #'romacs-jabber-chat-sync-mam
  "C-c C-s" #'romacs-jabber-chat-search
  "C-c C-m" #'romacs-jabber-chat-muc-menu
  "C-c C-i" #'romacs-jabber-chat-info
  "C-c C-b" #'romacs-jabber
  "C-c }" #'romacs-jabber-next-unread
  "C-c {" #'romacs-jabber-prev-unread
  "C-c C-o" #'romacs-jabber-chat-menu)

(keymap-popup-annotate romacs-jabber-chat-mode-map
  romacs-jabber-chat-compose "Compose message"
  romacs-jabber-chat-reply "Reply to message"
  romacs-jabber-chat-edit "Edit message"
  romacs-jabber-chat-react "React with emoji"
  romacs-jabber-chat-retract "Retract / moderate"
  romacs-jabber-chat-upload "Upload file"
  romacs-jabber-chat-load-older "Load older history"
  romacs-jabber-chat-sync-mam "Sync server archive"
  romacs-jabber-chat-search "Search conversation"
  romacs-jabber-chat-muc-menu "Room actions"
  romacs-jabber-chat-info "Contact / room info"
  romacs-jabber "Roster"
  romacs-jabber-chat-next-message "Next message"
  romacs-jabber-chat-prev-message "Previous message"
  romacs-jabber-next-unread "Next unread chat"
  romacs-jabber-prev-unread "Previous unread chat")

(defvar-keymap romacs-jabber-muc-actions-map
  :doc "MUC room actions keymap."
  "p" #'romacs-jabber-muc-show-participants
  "t" #'romacs-jabber-muc-set-subject
  "i" #'romacs-jabber-muc-invite
  "b" #'romacs-jabber-muc-toggle-bookmark
  "k" #'romacs-jabber-muc-kick
  "B" #'romacs-jabber-muc-ban
  "l" #'romacs-jabber-muc-leave)

(keymap-popup-annotate romacs-jabber-muc-actions-map
  romacs-jabber-muc-show-participants "Participants"
  romacs-jabber-muc-set-subject "Set topic"
  romacs-jabber-muc-invite "Invite user"
  romacs-jabber-muc-toggle-bookmark "Bookmark room"
  romacs-jabber-muc-kick "Kick nick"
  romacs-jabber-muc-ban "Ban JID"
  romacs-jabber-muc-leave "Leave room")

(define-derived-mode romacs-jabber-chat-mode fundamental-mode "Jabber-Chat"
  "Read-only text transcript mode for `romacs-jabber' 1-on-1 and MUC chats.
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
              romacs-jabber-chat--styled-cache (make-hash-table :test #'eql))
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

(defun romacs-jabber-chat-find-buffer (account peer)
  "Return the live chat buffer for ACCOUNT and PEER, or nil."
  (let ((buf (gethash (cons account peer) romacs-jabber-chat--buffers)))
    (if (buffer-live-p buf) buf nil)))

(defun romacs-jabber-chat--on-kill ()
  "Remove dying chat buffer from the registry."
  (when (and romacs-jabber-chat--account romacs-jabber-chat--peer)
    (remhash (cons romacs-jabber-chat--account romacs-jabber-chat--peer)
             romacs-jabber-chat--buffers)))

(defun romacs-jabber-chat--configure-bug-reference (peer)
  "Enable `bug-reference-mode' if PEER matches `romacs-jabber-bug-reference-alist'."
  (when-let* ((entry (cl-find-if (lambda (e) (string-match-p (car e) peer))
                                 romacs-jabber-bug-reference-alist)))
    (setq-local bug-reference-bug-regexp (nth 1 entry)
                bug-reference-url-format (nth 2 entry))
    (bug-reference-mode 1)))

(defun romacs-jabber-chat-open (account peer &optional type title)
  "Open or switch to the chat buffer for ACCOUNT and PEER.
TYPE is \"chat\" or \"groupchat\".  Loads history asynchronously."
  (let* ((conv-type (or type "chat"))
         (existing (romacs-jabber-chat-find-buffer account peer))
         (buf (or existing
                  (generate-new-buffer
                   (format "*jabber:%s%s*"
                           (if (equal conv-type "groupchat") "#" "")
                           (or title peer))))))
    (unless existing
      (with-current-buffer buf
        (romacs-jabber-chat-mode)
        (setq romacs-jabber-chat--account account
              romacs-jabber-chat--peer peer
              romacs-jabber-chat--type conv-type
              romacs-jabber-chat--title (or title peer))
        (puthash (cons account peer) buf romacs-jabber-chat--buffers)
        (romacs-jabber-chat--configure-bug-reference peer)
        (romacs-jabber-chat--load-initial buf)))
    (pop-to-buffer-same-window buf)
    (romacs-jabber-chat--mark-read buf)
    buf))

(defun romacs-jabber-chat-participants (buffer)
  "Return list of participant nick strings for MUC BUFFER."
  (when (buffer-live-p buffer)
    (mapcar (lambda (p) (gethash "nick" p))
            (buffer-local-value 'romacs-jabber-chat--participants buffer))))

;;; Header & Pure Aligned Rendering

(defun romacs-jabber-chat--header-line ()
  "Build the semantic faced header line for the current chat buffer."
  (let* ((is-muc (equal romacs-jabber-chat--type "groupchat"))
         (glyph (if is-muc
                    (romacs-jabber-look-room-glyph t)
                  (romacs-jabber-look-presence-dot romacs-jabber-chat--show)))
         (name (propertize (or romacs-jabber-chat--title romacs-jabber-chat--peer "")
                           'face 'bold))
         (meta (cond
                (romacs-jabber-chat--typing
                 (propertize (format " · %s typing…" romacs-jabber-chat--typing)
                             'face 'romacs-jabber-typing))
                (is-muc
                 (let ((n (length romacs-jabber-chat--participants))
                       (subj romacs-jabber-chat--subject))
                   (propertize
                    (concat (if (> n 0) (format " · %d online" n) "")
                            (if (and subj (not (string-empty-p subj)))
                                (format " · %s" (truncate-string-to-width subj 60 nil nil "…"))
                              ""))
                    'face 'romacs-jabber-muted)))
                ((and romacs-jabber-chat--status (not (string-empty-p romacs-jabber-chat--status)))
                 (propertize (format " · %s" romacs-jabber-chat--status)
                             'face 'romacs-jabber-muted))
                (t "")))
         (sync (if romacs-jabber-chat--mam-syncing
                   (propertize " · syncing…" 'face 'romacs-jabber-state)
                 "")))
    (concat " " glyph " " name meta sync)))

(defun romacs-jabber-chat--day-separator (label first-p)
  "Format a muted full-width day divider for LABEL."
  (let ((rule (propertize " " 'face '(:strike-through t :inherit romacs-jabber-date-rule)
                          'display '(space :align-to (- right 2)))))
    (concat (if first-p "" "\n")
            (propertize label 'face 'romacs-jabber-date-sep)
            "  "
            rule
            "\n")))

(defun romacs-jabber-chat--author-header (ts author self-p)
  "Build the single canonical flush-left speaker header line."
  (concat (propertize (romacs-jabber-look-time ts) 'face 'romacs-jabber-timestamp)
          " "
          (propertize author 'face (romacs-jabber-look-author-face author self-p))
          "\n"))

(defun romacs-jabber-chat--strip-reply-fallback (body reply-prev)
  "Strip leading XEP-0461 `> ...' / `>> ...' fallback lines when REPLY-PREV is shown."
  (if (not (hash-table-p reply-prev))
      body
    (let ((lines (split-string (or body "") "\n")))
      (while (and lines (> (romacs-jabber-look--quote-depth (car lines)) 0))
        (setq lines (cdr lines)))
      (while (and lines (string-empty-p (string-trim (car lines))))
        (setq lines (cdr lines)))
      (if lines (string-join lines "\n") body))))

(defun romacs-jabber-chat--format-reactions (msg)
  "Render quiet glass reaction chips for MSG, or \"\"."
  (let ((reacts (gethash "reactions" msg)))
    (if (null reacts)
        ""
      (concat
       (mapconcat
        (lambda (r)
          (propertize (format " %s %d " (gethash "emoji" r) (gethash "count" r))
                      'face 'romacs-jabber-reaction
                      'help-echo (string-join (gethash "senders" r) ", ")))
        reacts " ")
       "\n"))))

(defun romacs-jabber-chat--format-oob (msg)
  "Render OOB attachment lines for MSG when not already present in body."
  (let ((oob (gethash "oob" msg))
        (body (or (gethash "body" msg) "")))
    (if (null oob)
        ""
      (let ((extra (cl-remove-if
                    (lambda (item)
                      (let ((url (gethash "url" item)))
                        (and (stringp url) (string-search url body))))
                    oob)))
        (mapconcat
         (lambda (item)
           (let* ((url (gethash "url" item))
                  (desc (gethash "desc" item))
                  (txt (if (and desc (not (string-empty-p desc)))
                           (format "[%s] %s" desc url)
                         url)))
             (concat (propertize txt 'face 'romacs-jabber-attachment) "\n")))
         extra "")))))

(defun romacs-jabber-chat--slab-meta-suffix (suffix)
  "Build right-aligned SUFFIX string inside a code slab aligned to `(- right 2)'."
  (let* ((trimmed (string-trim-left suffix))
         (w (string-width trimmed))
         (gap (propertize " "
                          'face 'romacs-jabber-style-block
                          'display (list 'space :align-to (list '- 'right (+ 4 w))))))
    (add-face-text-property 0 (length trimmed) 'romacs-jabber-style-block t trimmed)
    (concat gap trimmed (romacs-jabber-chat--slab-pad))))

(defun romacs-jabber-chat--slab-pad ()
  "Pad a code slab line cleanly to the same right edge `(- right 2)' as day rules."
  (propertize " "
              'face 'romacs-jabber-style-block
              'display '(space :align-to (- right 2))))

(defun romacs-jabber-chat--format-body-lines (body suffix)
  "Format flush-left BODY lines with subtle code slabs and optional SUFFIX."
  (let* ((code-pfx (concat (propertize "▎" 'face '(romacs-jabber-muted romacs-jabber-style-block))
                           (propertize " " 'face 'romacs-jabber-style-block)))
         (lines (split-string (or body "") "\n"))
         (last-idx (1- (length lines)))
         (idx 0))
    (mapconcat
     (lambda (ln)
       (let* ((is-code (get-text-property 0 'romacs-jabber-code-line ln))
              (is-last (= idx last-idx))
              (tail (cond
                     ((and is-code is-last (not (string-empty-p suffix)))
                      (romacs-jabber-chat--slab-meta-suffix suffix))
                     (is-code
                      (romacs-jabber-chat--slab-pad))
                     (is-last suffix)
                     (t "")))
              (line-str (concat (if is-code code-pfx "") ln tail "\n")))
         (setq idx (1+ idx))
         (when is-code
           (add-face-text-property (length code-pfx) (1- (length line-str))
                                   'romacs-jabber-style-block t line-str))
         line-str))
     lines "")))

(defun romacs-jabber-chat--msg-has-block-p (msg)
  "Non-nil when non-retracted MSG contains a visual block (fenced code or reactions)."
  (and (hash-table-p msg)
       (not (eq (gethash "retracted" msg) t))
       (or (string-match-p "^```" (or (gethash "body" msg) ""))
           (gethash "reactions" msg))))

(defun romacs-jabber-chat--format-message (msg styled-body prev-msg)
  "Format one message hash table MSG flush-left for clean visual wrapping."
  (let* ((id (gethash "id" msg))
         (ts (gethash "timestamp" msg))
         (dir (gethash "direction" msg))
         (self-p (equal dir "out"))
         (author (or (gethash "sender_nick" msg)
                     (if self-p "me" (gethash "peer" msg))))
         (same-day (and prev-msg
                        (equal (romacs-jabber-look-date-day ts)
                               (romacs-jabber-look-date-day (gethash "timestamp" prev-msg)))))
         (grouped (and same-day prev-msg
                       (equal author (or (gethash "sender_nick" prev-msg)
                                         (if (equal (gethash "direction" prev-msg) "out")
                                             "me" (gethash "peer" prev-msg))))
                       (< (- (or ts 0) (or (gethash "timestamp" prev-msg) 0)) 300)))
         (day-banner (if same-day "" (romacs-jabber-chat--day-separator
                                      (romacs-jabber-look-date-day ts) (null prev-msg))))
         (retracted (eq (gethash "retracted" msg) t))
         (edited-tag (if (and (not retracted) (eq (gethash "edited" msg) t))
                         (propertize " (edited)" 'face 'romacs-jabber-muted)
                       ""))
         (receipt (romacs-jabber-look-receipt msg))
         (prev-has-block (and grouped (romacs-jabber-chat--msg-has-block-p prev-msg)))
         (gap (if (or (and (not grouped) prev-msg same-day) prev-has-block) "\n" ""))
         (header (if grouped
                     ""
                   (romacs-jabber-chat--author-header ts author self-p)))
         (reply-prev (gethash "reply_preview" msg))
         (reply-line (if (hash-table-p reply-prev)
                         (concat
                          (propertize
                           (format "↳ %s: %s"
                                   (or (gethash "sender_nick" reply-prev) "?")
                                   (romacs-jabber-look-plain-preview (gethash "body" reply-prev) 68))
                           'face 'romacs-jabber-reply-quote)
                          "\n")
                       ""))
         (raw-body (if retracted
                       (propertize "message retracted" 'face 'romacs-jabber-retracted)
                     (romacs-jabber-chat--strip-reply-fallback
                      (or styled-body (gethash "body" msg) "")
                      reply-prev)))
         (meta-suffix (concat edited-tag receipt))
         (body-block (romacs-jabber-chat--format-body-lines raw-body meta-suffix))
         (span (propertize
                (concat header reply-line body-block
                        (romacs-jabber-chat--format-oob msg)
                        (romacs-jabber-chat--format-reactions msg))
                'romacs-jabber-msg-span id))
         (block (concat day-banner gap span)))
    (propertize block 'romacs-jabber-msg-id id)))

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
                  (setq prev m)))
              (setq romacs-jabber-chat--end-marker (point-marker))
              ;; Bottom breathing room so a 2-line floating composer never crowds the last line.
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

(defun romacs-jabber-chat--merge-loaded-messages (loaded existing)
  "Combine LOADED page with EXISTING messages in exact chronological (timestamp, id) order.
Prefers EXISTING records when an ID is already present so fresher live edits win."
  (let ((by-id (make-hash-table :test #'eql))
        (out nil))
    (dolist (m loaded)
      (puthash (gethash "id" m) m by-id))
    (dolist (m existing)
      (puthash (gethash "id" m) m by-id))
    (maphash (lambda (_id m) (push m out)) by-id)
    (sort out (lambda (a b)
                (let ((ta (or (gethash "timestamp" a) 0))
                      (tb (or (gethash "timestamp" b) 0)))
                  (if (/= ta tb)
                      (< ta tb)
                    (< (or (gethash "id" a) 0) (or (gethash "id" b) 0))))))))

(defun romacs-jabber-chat--load-initial (buf &optional preserve-position)
  "Load message page for BUF asynchronously, styling via worker VM.
When PRESERVE-POSITION is non-nil (e.g. reload after MAM archive sync), retains
already-loaded depth, merges chronologically, and never steals point."
  (with-current-buffer buf
    (let ((gen (cl-incf romacs-jabber-chat--generation))
          (acc romacs-jabber-chat--account)
          (peer romacs-jabber-chat--peer)
          (is-muc (equal romacs-jabber-chat--type "groupchat"))
          (limit (if preserve-position
                     (max romacs-jabber-backlog-number
                          (+ (length romacs-jabber-chat--messages) 50))
                   romacs-jabber-backlog-number)))
      (romacs-jabber-rpc-request
       "messages.list"
       (romacs-jabber-rpc-object "account" acc "peer" peer "limit" limit)
       (lambda (res err)
         (cond
          (err (message "Failed to load messages for %s: %s"
                        peer (romacs-jabber-rpc-error-message err)))
          ((and res (buffer-live-p buf)
                (= gen (buffer-local-value 'romacs-jabber-chat--generation buf)))
           (let ((msgs (gethash "messages" res))
                 (has-more (eq (gethash "has_more" res) t)))
             (romacs-jabber-worker-style-batch
              msgs
              (lambda (styled-map)
                (when (and (buffer-live-p buf)
                           (= gen (buffer-local-value 'romacs-jabber-chat--generation buf)))
                  (let ((stay-bottom nil))
                    (with-current-buffer buf
                      (setq stay-bottom (or (not preserve-position)
                                            (romacs-jabber-chat--at-end-p (get-buffer-window buf t)))
                            romacs-jabber-chat--has-more has-more)
                      (romacs-jabber-chat--merge-styled-cache styled-map msgs)
                      (romacs-jabber-chat--set-messages
                       (romacs-jabber-chat--merge-loaded-messages
                        msgs romacs-jabber-chat--messages)))
                    (romacs-jabber-chat--render-all buf nil stay-bottom))
                  (unless preserve-position
                    (romacs-jabber-chat--mark-read buf))))))))))
      (when (and is-muc (not preserve-position))
        (romacs-jabber-rpc-request
         "muc.participants"
         (romacs-jabber-rpc-object "account" acc "room" peer)
         (lambda (res err)
           (cond
            (err (message "Failed to load room participants: %s"
                          (romacs-jabber-rpc-error-message err)))
            ((and res (buffer-live-p buf))
             (with-current-buffer buf
               (setq romacs-jabber-chat--participants (gethash "participants" res)
                     romacs-jabber-chat--subject (gethash "subject" res))
               (force-mode-line-update))))))))))

(defun romacs-jabber-chat--mark-read (buf)
  "Mark BUF's conversation read on the daemon and send displayed chat marker."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (romacs-jabber-rpc-request
       "messages.mark_read"
       (romacs-jabber-rpc-object
        "account" romacs-jabber-chat--account
        "peer" romacs-jabber-chat--peer
        "type" romacs-jabber-chat--type
        "message_id" (or romacs-jabber-chat--last-in-id :omit))))))

(defun romacs-jabber-chat--insert-live-message (buf msg styled &optional cache-p)
  "Insert live MSG with STYLED text into BUF in O(1) time.
Only caches STYLED in `romacs-jabber-chat--styled-cache' when CACHE-P is non-nil."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (let ((id (gethash "id" msg)))
        (unless (gethash id romacs-jabber-chat--msg-index)
          (let* ((prev (car romacs-jabber-chat--tail))
                 (win (get-buffer-window buf t))
                 (end-pos (if (markerp romacs-jabber-chat--end-marker)
                              (marker-position romacs-jabber-chat--end-marker)
                            (point-max)))
                 (at-end (romacs-jabber-chat--at-end-p win))
                 (entry (romacs-jabber-chat--append-msg msg))
                 (formatted (romacs-jabber-chat--format-message msg styled prev)))
            (when cache-p
              (romacs-jabber-chat--cache-put id (gethash "body" msg) styled))
            (setq romacs-jabber-chat--typing nil)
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
            (when at-end
              (romacs-jabber-chat--goto-last-message win))
            (when (eq (window-buffer (selected-window)) buf)
              (romacs-jabber-chat--mark-read buf))
            entry))))))

(defun romacs-jabber-chat-handle-message (msg)
  "Append live MSG in exact arrival order in O(1), offloading heavy styling to a worker VM."
  (when-let* ((buf (romacs-jabber-chat-find-buffer (gethash "account" msg)
                                                   (gethash "peer" msg))))
    (let ((id (gethash "id" msg)))
      (unless (gethash id (buffer-local-value 'romacs-jabber-chat--msg-index buf))
        (if (romacs-jabber-worker-heavy-p msg)
            ;; Reserve exact ordered slot immediately without caching unstyled placeholder.
            (when (romacs-jabber-chat--insert-live-message
                   buf msg (or (gethash "body" msg) "") nil)
              (let ((gen (with-current-buffer buf (romacs-jabber-chat--bump-style-gen id))))
                (romacs-jabber-worker-style-one
                 msg (lambda (styled)
                       (when (buffer-live-p buf)
                         (with-current-buffer buf
                           (when (eql (gethash id romacs-jabber-chat--style-gens) gen)
                             (when-let* ((cur (gethash id romacs-jabber-chat--msg-index)))
                               (romacs-jabber-chat--apply-live-update buf cur styled nil t)))))))))
          (romacs-jabber-chat--insert-live-message
           buf msg (romacs-jabber-look-style-body (or (gethash "body" msg) "") t) t))))))

(defun romacs-jabber-chat--apply-live-update (buf msg styled &optional force-gap-sync cache-p)
  "Replace an existing message's buffer region in BUF in O(1), keeping subsequent markers exact.
Caches STYLED in `romacs-jabber-chat--styled-cache' unless CACHE-P is explicitly `skip'."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (let* ((id (gethash "id" msg))
             (entry (gethash id romacs-jabber-chat--entry-index)))
        (when entry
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
              (let* ((end (or (next-single-property-change beg 'romacs-jabber-msg-id)
                              (point-max)))
                     (formatted (romacs-jabber-chat--format-message msg styled prev)))
                (with-silent-modifications
                  (let ((inhibit-read-only t))
                    (save-excursion
                      (goto-char beg)
                      (delete-region beg end)
                      (set-marker beg-mk beg)
                      (insert formatted)
                      (let ((new-end (point)))
                        (if (eq cell romacs-jabber-chat--tail)
                            (if (markerp romacs-jabber-chat--end-marker)
                                (set-marker romacs-jabber-chat--end-marker new-end)
                              (setq romacs-jabber-chat--end-marker (copy-marker new-end)))
                          (when-let* ((next-msg (cadr cell))
                                      (next-entry (gethash (gethash "id" next-msg)
                                                           romacs-jabber-chat--entry-index)))
                            (if (markerp (aref next-entry 2))
                                (set-marker (aref next-entry 2) new-end)
                              (aset next-entry 2 (copy-marker new-end)))))))))
                (when (and block-changed (cadr cell))
                  (let* ((next-msg (cadr cell))
                         (cached (romacs-jabber-chat--cache-get next-msg))
                         (heavy-miss (and (null cached) (romacs-jabber-worker-heavy-p next-msg)))
                         (next-styled (cond
                                       (cached cached)
                                       (heavy-miss (or (gethash "body" next-msg) ""))
                                       (t (romacs-jabber-look-style-body
                                           (or (gethash "body" next-msg) "") t)))))
                    (romacs-jabber-chat--apply-live-update
                     buf next-msg next-styled nil (if heavy-miss 'skip t))))))))))))

(defun romacs-jabber-chat-handle-update (msg)
  "Replace an existing message's buffer region in O(1), offloading heavy styling to a worker VM."
  (when-let* ((buf (romacs-jabber-chat-find-buffer (gethash "account" msg)
                                                   (gethash "peer" msg)))
              (id (gethash "id" msg))
              (entry (gethash id (buffer-local-value 'romacs-jabber-chat--entry-index buf))))
    (let* ((old-msg (car (aref entry 0)))
           (gap-changed (not (eq (not (romacs-jabber-chat--msg-has-block-p old-msg))
                                 (not (romacs-jabber-chat--msg-has-block-p msg)))))
           (gen (with-current-buffer buf
                  (setcar (aref entry 0) msg)
                  (puthash id msg romacs-jabber-chat--msg-index)
                  (romacs-jabber-chat--bump-style-gen id))))
      (if (romacs-jabber-worker-heavy-p msg)
          (romacs-jabber-worker-style-one
           msg (lambda (styled)
                 (when (buffer-live-p buf)
                   (with-current-buffer buf
                     (when (eql (gethash id romacs-jabber-chat--style-gens) gen)
                       (romacs-jabber-chat--apply-live-update buf msg styled gap-changed t))))))
        (romacs-jabber-chat--apply-live-update
         buf msg (romacs-jabber-look-style-body (or (gethash "body" msg) "") t) gap-changed t)))))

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
     (when-let* ((buf (romacs-jabber-chat-find-buffer (gethash "account" params)
                                                      (gethash "bare_jid" params))))
       (with-current-buffer buf
         (setq romacs-jabber-chat--show (gethash "show" params)
               romacs-jabber-chat--status (gethash "status" params))
         (force-mode-line-update))))
    ("chatstate.changed"
     (when-let* ((buf (romacs-jabber-chat-find-buffer (gethash "account" params)
                                                      (gethash "peer" params))))
       (with-current-buffer buf
         (setq romacs-jabber-chat--typing
               (when (equal (gethash "state" params) "composing")
                 (or (gethash "nick" params) romacs-jabber-chat--title "peer")))
         (force-mode-line-update))))
    ("muc.state"
     (when-let* ((buf (romacs-jabber-chat-find-buffer (gethash "account" params)
                                                      (gethash "room" params))))
       (with-current-buffer buf
         (setq romacs-jabber-chat--participants (gethash "participants" params)
               romacs-jabber-chat--subject (gethash "subject" params))
         (force-mode-line-update))))
    ("mam.progress"
     (when-let* ((peer (gethash "peer" params))
                 (buf (romacs-jabber-chat-find-buffer (gethash "account" params) peer)))
       (with-current-buffer buf
         (setq romacs-jabber-chat--mam-syncing (not (eq (gethash "done" params) t)))
         (force-mode-line-update)
         (when (eq (gethash "done" params) t)
           (romacs-jabber-chat--load-initial buf t)))))))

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
      (or (gethash "server_id" msg)
          (gethash "origin_id" msg)
          (gethash "stanza_id" msg))
    (or (gethash "origin_id" msg)
        (gethash "stanza_id" msg)
        (gethash "server_id" msg))))

(defun romacs-jabber-chat-send (buf text &optional context on-result)
  "Send TEXT from BUF using CONTEXT (`:mode' send, reply, or edit).
Optional ON-RESULT is called as (ON-RESULT RESULT ERR) when the RPC completes."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (pcase (plist-get context :mode)
        ('edit
         (romacs-jabber-rpc-request
          "messages.correct"
          (romacs-jabber-rpc-object
           "account" romacs-jabber-chat--account
           "peer" romacs-jabber-chat--peer
           "type" romacs-jabber-chat--type
           "replace_id" (plist-get context :id)
           "reply_to_id" (or (plist-get context :reply-to-id) :omit)
           "reply_to_jid" (or (plist-get context :reply-to-jid) :omit)
           "body" text)
          on-result))
        (_
         (romacs-jabber-rpc-request
          "messages.send"
          (romacs-jabber-rpc-object
           "account" romacs-jabber-chat--account
           "peer" romacs-jabber-chat--peer
           "type" romacs-jabber-chat--type
           "body" text
           "reply_to_id" (or (plist-get context :id) :omit)
           "reply_to_jid" (or (plist-get context :jid) :omit)
           "oob_url" (or (plist-get context :oob-url) :omit))
          on-result))))))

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
   (and (characterp last-command-event)
        (make-string n last-command-event))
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

(defun romacs-jabber-chat-reply ()
  "Reply to the message at point using XEP-0461."
  (interactive nil romacs-jabber-chat-mode)
  (let* ((msg (romacs-jabber-chat--message-at-point))
         (tid (romacs-jabber-chat--wire-id msg))
         (nick (gethash "sender_nick" msg))
         (target-jid (if (equal romacs-jabber-chat--type "groupchat")
                         (or (gethash "sender_jid" msg)
                             (and (stringp nick) (not (string-empty-p nick))
                                  (format "%s/%s" romacs-jabber-chat--peer nick))
                             romacs-jabber-chat--peer)
                       romacs-jabber-chat--peer))
         (preview (format "%s: %s"
                          (or nick (gethash "peer" msg))
                          (romacs-jabber-look-plain-preview (gethash "body" msg)))))
    (unless tid (user-error "Message has no XMPP ID to reply to"))
    (romacs-jabber-composer-open
     (current-buffer)
     (list :mode 'reply :id tid :jid target-jid :preview preview))))

(defun romacs-jabber-chat-edit ()
  "Edit/correct your own message at point using XEP-0308."
  (interactive nil romacs-jabber-chat-mode)
  (let* ((msg (romacs-jabber-chat--message-at-point))
         (tid (or (gethash "stanza_id" msg) (gethash "origin_id" msg))))
    (unless (equal (gethash "direction" msg) "out")
      (user-error "You can only edit your own messages"))
    (unless tid (user-error "Message has no ID to correct"))
    (let* ((editable (romacs-jabber-chat--strip-reply-fallback
                      (or (gethash "body" msg) "")
                      (gethash "reply_preview" msg)))
           (ctx (list :mode 'edit
                      :id tid
                      :preview (romacs-jabber-look-plain-preview editable 60)
                      :reply-to-id (gethash "reply_to_id" msg)
                      :reply-to-jid (gethash "reply_to_jid" msg))))
      (romacs-jabber-composer-open (current-buffer) ctx editable))))

(defun romacs-jabber-chat-react ()
  "React to the message at point with an emoji (XEP-0444)."
  (interactive nil romacs-jabber-chat-mode)
  (let* ((msg (romacs-jabber-chat--message-at-point))
         (tid (romacs-jabber-chat--wire-id msg)))
    (unless tid (user-error "Message has no XMPP ID"))
    (let* ((clear-opt "Clear my reaction")
           (pick (completing-read
                  "React with emoji (empty cancels): "
                  (list "👍" "❤️" "🔥" "😂" "👀" "🎉" "👎" clear-opt)
                  nil nil)))
      (unless (string-empty-p (string-trim pick))
        (romacs-jabber-rpc-request
         "messages.react"
         (romacs-jabber-rpc-object
          "account" romacs-jabber-chat--account
          "peer" romacs-jabber-chat--peer
          "type" romacs-jabber-chat--type
          "target_id" tid
          "emojis" (if (equal pick clear-opt) [] (vector (string-trim pick))))
         (romacs-jabber-chat--rpc-callback "Reaction"))))))

(defun romacs-jabber-chat-retract ()
  "Retract (or moderate in MUC) the message at point."
  (interactive nil romacs-jabber-chat-mode)
  (let* ((msg (romacs-jabber-chat--message-at-point))
         (tid (romacs-jabber-chat--wire-id msg)))
    (unless tid (user-error "Message has no XMPP ID"))
    (when (yes-or-no-p "Retract this message? ")
      (let ((reason (when (and (equal romacs-jabber-chat--type "groupchat")
                               (not (equal (gethash "direction" msg) "out")))
                      (read-string "Moderation reason (optional): "))))
        (romacs-jabber-rpc-request
         "messages.retract"
         (romacs-jabber-rpc-object
          "account" romacs-jabber-chat--account
          "peer" romacs-jabber-chat--peer
          "type" romacs-jabber-chat--type
          "target_id" tid
          "reason" (if (and (stringp reason) (not (string-empty-p reason))) reason :omit))
         (romacs-jabber-chat--rpc-callback "Retract"))))))

(defun romacs-jabber-chat-upload (file)
  "Upload FILE via XEP-0363 HTTP Upload and append its URL to the composer."
  (interactive "fUpload file: " romacs-jabber-chat-mode)
  (let ((buf (current-buffer)))
    (message "Uploading %s…" (file-name-nondirectory file))
    (romacs-jabber-rpc-request
     "upload.file"
     (romacs-jabber-rpc-object "account" romacs-jabber-chat--account "path" (expand-file-name file))
     (lambda (res err)
       (if err
           (message "Upload failed: %s" (romacs-jabber-rpc-error-message err))
         (when (buffer-live-p buf)
           (romacs-jabber-composer-insert-url buf (gethash "get_url" res))))))))

(defun romacs-jabber-chat-load-older ()
  "Page older messages from SQLite (or sync MAM if none remain locally)."
  (interactive nil romacs-jabber-chat-mode)
  (let* ((buf (current-buffer))
         (first-id (and romacs-jabber-chat--messages
                        (gethash "id" (car romacs-jabber-chat--messages)))))
    (if (and first-id romacs-jabber-chat--has-more)
        (let ((gen romacs-jabber-chat--generation))
          (romacs-jabber-rpc-request
           "messages.list"
           (romacs-jabber-rpc-object
            "account" romacs-jabber-chat--account
            "peer" romacs-jabber-chat--peer
            "before_id" first-id
            "limit" romacs-jabber-backlog-number)
           (lambda (res err)
             (cond
              (err (message "Failed to load older messages: %s"
                            (romacs-jabber-rpc-error-message err)))
              ((and res (buffer-live-p buf)
                    (= gen (buffer-local-value 'romacs-jabber-chat--generation buf)))
               (let ((older (gethash "messages" res))
                     (has-more (eq (gethash "has_more" res) t)))
                 (romacs-jabber-worker-style-batch
                  older
                  (lambda (styled-older)
                    (when (and (buffer-live-p buf)
                               (= gen (buffer-local-value 'romacs-jabber-chat--generation buf)))
                      (with-current-buffer buf
                        (setq romacs-jabber-chat--has-more has-more)
                        (romacs-jabber-chat--merge-styled-cache styled-older older)
                        (romacs-jabber-chat--set-messages
                         (romacs-jabber-chat--merge-loaded-messages
                          older romacs-jabber-chat--messages)))
                      (romacs-jabber-chat--render-all buf nil))))))))))
      (romacs-jabber-chat-sync-mam))))

(defun romacs-jabber-chat-sync-mam ()
  "Trigger background XEP-0313 MAM archive sync for this conversation."
  (interactive nil romacs-jabber-chat-mode)
  (let ((buf (current-buffer)))
    (setq romacs-jabber-chat--mam-syncing t)
    (force-mode-line-update)
    (romacs-jabber-rpc-request
     "mam.sync"
     (romacs-jabber-rpc-object
      "account" romacs-jabber-chat--account
      "peer" romacs-jabber-chat--peer
      "max" 100)
     (romacs-jabber-chat--rpc-callback
      "Archive sync"
      (lambda ()
        (when (buffer-live-p buf)
          (with-current-buffer buf
            (setq romacs-jabber-chat--mam-syncing nil)
            (force-mode-line-update))))))))

(defun romacs-jabber-chat-search (query)
  "Search messages in this conversation via SQLite FTS5."
  (interactive "sSearch conversation: " romacs-jabber-chat-mode)
  (require 'romacs-jabber-search)
  (romacs-jabber-search query romacs-jabber-chat--account romacs-jabber-chat--peer))

(defun romacs-jabber-chat-info ()
  "Fetch and display vCard info for this peer."
  (interactive nil romacs-jabber-chat-mode)
  (let ((acc romacs-jabber-chat--account)
        (peer romacs-jabber-chat--peer))
    (romacs-jabber-rpc-request
     "vcard.get" (romacs-jabber-rpc-object "account" acc "jid" peer)
     (lambda (res err)
       (if err
           (message "Info for %s: %s" peer (romacs-jabber-rpc-error-message err))
         (let ((vc (and (hash-table-p res) (gethash "vcard" res))))
           (if (hash-table-p vc)
               (message "%s · name: %s, nick: %s, email: %s"
                        peer
                        (or (gethash "full_name" vc) "-")
                        (or (gethash "nickname" vc) "-")
                        (or (gethash "email" vc) "-"))
             (message "%s · no vCard available" peer))))))))

(defun romacs-jabber-chat-next-message ()
  "Move point to the next message in the transcript."
  (interactive nil romacs-jabber-chat-mode)
  (let* ((cur (get-text-property (point) 'romacs-jabber-msg-span))
         (pos (next-single-property-change (point) 'romacs-jabber-msg-span)))
    (while (and pos (or (null (get-text-property pos 'romacs-jabber-msg-span))
                        (eql (get-text-property pos 'romacs-jabber-msg-span) cur)))
      (setq pos (next-single-property-change pos 'romacs-jabber-msg-span)))
    (when pos
      (goto-char pos))))

(defun romacs-jabber-chat-prev-message ()
  "Move point to the start of the previous message in the transcript (O(1))."
  (interactive nil romacs-jabber-chat-mode)
  (let* ((cur-bounds (romacs-jabber-chat--span-bounds-near (point)))
         (pos (if cur-bounds (cadr cur-bounds) (point))))
    (while (and (> pos (point-min))
                (null (get-text-property (1- pos) 'romacs-jabber-msg-span)))
      (setq pos (or (previous-single-property-change pos 'romacs-jabber-msg-span)
                    (point-min))))
    (when (> pos (point-min))
      (when-let* ((prev-bounds (romacs-jabber-chat--span-bounds-near (1- pos))))
        (goto-char (cadr prev-bounds))))))

;;; MUC commands

(define-derived-mode romacs-jabber-members-mode romacs-list-mode "Jabber-Members"
  "Read-only `romacs-list-mode' view of MUC room participants."
  (setq-local cursor-type nil
              romacs-list-line-function #'romacs-jabber-muc--format-participant
              romacs-list-empty-function (lambda () (propertize "\n  No participants." 'face 'romacs-jabber-muted))))

(defun romacs-jabber-muc--format-participant (row width)
  "Render one participant ROW at WIDTH columns using `romacs-list-cells'."
  (romacs-list-cells
   (list (cons (lambda (_)
                 (concat "  " (romacs-jabber-look-presence-dot (plist-get row :show))
                         " " (propertize (plist-get row :nick) 'face 'bold)))
               26)
         (cons (lambda (_) (propertize (or (plist-get row :role) "") 'face 'romacs-jabber-muted)) 14)
         (cons (lambda (_) (propertize (or (plist-get row :jid) "") 'face 'romacs-jabber-muted)) 'fill))
   row width))

(defun romacs-jabber-muc-show-participants ()
  "Display the current room's participants in a native `romacs-list-mode' buffer."
  (interactive nil romacs-jabber-chat-mode)
  (romacs-jabber-chat--require-muc)
  (let* ((room romacs-jabber-chat--peer)
         (parts romacs-jabber-chat--participants)
         (rows (mapcar (lambda (p)
                         (list :id (or (gethash "nick" p) "?")
                               :nick (or (gethash "nick" p) "?")
                               :show (gethash "show" p)
                               :role (gethash "role" p)
                               :jid (gethash "jid" p)))
                       parts))
         (buf (get-buffer-create (format "*jabber-members:%s*" room))))
    (with-current-buffer buf
      (unless (derived-mode-p 'romacs-jabber-members-mode)
        (romacs-jabber-members-mode))
      (setq-local header-line-format
                  (concat "  " (romacs-jabber-look-room-glyph t) " "
                          (propertize room 'face 'bold)
                          (propertize (format " · %d participants" (length rows)) 'face 'romacs-jabber-muted)))
      (with-silent-modifications
        (romacs-list-render buf rows)))
    (pop-to-buffer buf)))

(defun romacs-jabber-muc-set-subject ()
  "Set this MUC room's topic."
  (interactive nil romacs-jabber-chat-mode)
  (romacs-jabber-chat--require-muc)
  (let ((subject (read-string "Room topic: " romacs-jabber-chat--subject)))
    (romacs-jabber-rpc-request
     "muc.subject"
     (romacs-jabber-rpc-object "account" romacs-jabber-chat--account
                               "room" romacs-jabber-chat--peer
                               "subject" subject)
     (romacs-jabber-chat--rpc-callback "Set topic"))))

(defun romacs-jabber-muc-invite ()
  "Invite a JID into this MUC room."
  (interactive nil romacs-jabber-chat-mode)
  (romacs-jabber-chat--require-muc)
  (let* ((jid (string-trim (read-string "Invite JID: ")))
         (_ (when (string-empty-p jid) (user-error "JID required")))
         (reason (read-string "Reason (optional): ")))
    (romacs-jabber-rpc-request
     "muc.invite"
     (romacs-jabber-rpc-object "account" romacs-jabber-chat--account
                               "room" romacs-jabber-chat--peer
                               "jid" jid
                               "reason" (if (string-empty-p reason) :omit reason))
     (romacs-jabber-chat--rpc-callback "Invite"))))

(defun romacs-jabber-muc-toggle-bookmark ()
  "Bookmark this MUC room with autojoin enabled (XEP-0402)."
  (interactive nil romacs-jabber-chat-mode)
  (romacs-jabber-chat--require-muc)
  (romacs-jabber-rpc-request
   "bookmarks.set"
   (romacs-jabber-rpc-object "account" romacs-jabber-chat--account
                             "jid" romacs-jabber-chat--peer
                             "name" romacs-jabber-chat--title
                             "autojoin" t)
   (lambda (_r err)
     (message "%s" (if err (romacs-jabber-rpc-error-message err) "Room bookmarked")))))

(defun romacs-jabber-muc-kick ()
  "Kick a participant nick from this MUC room."
  (interactive nil romacs-jabber-chat-mode)
  (romacs-jabber-chat--require-muc)
  (let* ((nick (completing-read "Kick nick: " (romacs-jabber-chat-participants (current-buffer))))
         (_ (when (string-empty-p (string-trim nick)) (user-error "Nick required")))
         (reason (read-string "Reason (optional): ")))
    (romacs-jabber-rpc-request
     "muc.kick"
     (romacs-jabber-rpc-object "account" romacs-jabber-chat--account
                               "room" romacs-jabber-chat--peer
                               "nick" nick
                               "reason" (if (string-empty-p reason) :omit reason))
     (romacs-jabber-chat--rpc-callback "Kick"))))

(defun romacs-jabber-muc-ban ()
  "Ban a JID from this MUC room."
  (interactive nil romacs-jabber-chat-mode)
  (romacs-jabber-chat--require-muc)
  (let* ((jid (string-trim (read-string "Ban JID: ")))
         (_ (when (string-empty-p jid) (user-error "JID required")))
         (reason (read-string "Reason (optional): ")))
    (romacs-jabber-rpc-request
     "muc.ban"
     (romacs-jabber-rpc-object "account" romacs-jabber-chat--account
                               "room" romacs-jabber-chat--peer
                               "jid" jid
                               "reason" (if (string-empty-p reason) :omit reason))
     (romacs-jabber-chat--rpc-callback "Ban"))))

(defun romacs-jabber-muc-leave ()
  "Leave this MUC room and close its buffer once confirmed by the daemon."
  (interactive nil romacs-jabber-chat-mode)
  (romacs-jabber-chat--require-muc)
  (when (yes-or-no-p (format "Leave room %s? " romacs-jabber-chat--peer))
    (let ((buf (current-buffer)))
      (romacs-jabber-rpc-request
       "muc.leave"
       (romacs-jabber-rpc-object "account" romacs-jabber-chat--account
                                 "room" romacs-jabber-chat--peer)
       (lambda (_res err)
         (if err
             (message "Leave room failed: %s" (romacs-jabber-rpc-error-message err))
           (when (buffer-live-p buf)
             (if-let* ((win (get-buffer-window buf t)))
                 (with-selected-window win (quit-window t))
               (kill-buffer buf)))))))))

(provide 'romacs-jabber-chat)
;;; romacs-jabber-chat.el ends here
