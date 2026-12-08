;;; romacs-jabber-chat-format.el --- Pure chat transcript formatting  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Author: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Pure formatting helpers for `romacs-jabber-chat-mode' transcripts:
;; flush-left speaker headers, day rules, XEP-0245 /me actions, XEP-0380
;; encryption badges, XEP-0201 thread tags, XEP-0461 reply fallback stripping,
;; OOB attachment deduplication, code slabs, and reaction chips.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'romacs-jabber-look)

(defvar-local romacs-jabber-chat--account nil "Own bare JID for this chat buffer.")
(defvar-local romacs-jabber-chat--peer nil "Peer bare JID, MUC room JID, or MUC occupant JID.")
(defvar-local romacs-jabber-chat--type "chat" "Conversation type: \"chat\" or \"groupchat\".")
(defvar-local romacs-jabber-chat--thread-id nil "Optional XEP-0201 thread ID scoping this buffer.")
(defvar-local romacs-jabber-chat--thread-title nil "Optional local title for the current thread.")
(defvar-local romacs-jabber-chat--title nil "Display name or peer JID.")
(defvar-local romacs-jabber-chat--show "offline" "Current peer presence show.")
(defvar-local romacs-jabber-chat--status nil "Current peer presence status text.")
(defvar-local romacs-jabber-chat--subject nil "Current MUC room subject.")
(defvar-local romacs-jabber-chat--participants nil "List of MUC participant hash tables.")
(defvar-local romacs-jabber-chat--typing nil "Currently typing nick/label, or nil.")
(defvar-local romacs-jabber-chat--rtt-text nil "Live XEP-0301 real-time text preview from peer, or nil.")
(defvar-local romacs-jabber-chat--mam-syncing nil "Non-nil while MAM catch-up is active.")

(defun romacs-jabber-chat--header-line ()
  "Build the semantic faced header line for the current chat buffer."
  (let* ((is-muc (equal romacs-jabber-chat--type "groupchat"))
         (glyph (if is-muc
                    (romacs-jabber-look-room-glyph t)
                  (romacs-jabber-look-presence-dot romacs-jabber-chat--show)))
         (name (propertize (or romacs-jabber-chat--title romacs-jabber-chat--peer "")
                           'face 'romacs-jabber-header-title))
         (thread-tag
          (if romacs-jabber-chat--thread-id
              (propertize (format " · thread: %s"
                                  (or romacs-jabber-chat--thread-title
                                      (truncate-string-to-width romacs-jabber-chat--thread-id 16 nil nil "…")))
                          'face 'romacs-jabber-state)
            ""))
         (meta (cond
                ((and (stringp romacs-jabber-chat--rtt-text)
                      (not (string-empty-p romacs-jabber-chat--rtt-text)))
                 (propertize (format " · typing: %s"
                                     (truncate-string-to-width romacs-jabber-chat--rtt-text 48 nil nil "…"))
                             'face 'romacs-jabber-typing))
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
    (concat " " glyph " " name thread-tag meta sync)))

(defun romacs-jabber-chat--day-separator (label first-p)
  "Format a muted full-width day divider for LABEL."
  (let ((rule (propertize " " 'face '(:strike-through t :inherit romacs-jabber-date-rule)
                          'display '(space :align-to right))))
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

(defun romacs-jabber-chat--me-action-p (body)
  "Return non-nil when BODY is an XEP-0245 `/me ' action message."
  (and (stringp body)
       (string-prefix-p "/me " body)
       (> (length body) 4)))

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

(defun romacs-jabber-chat--code-rail ()
  "Return a seamless vertical rail prefix for code slabs per `doc/ui.org'."
  (let ((rail (if (display-graphic-p)
                  (propertize "▌"
                              'face '(romacs-jabber-muted romacs-jabber-style-block)
                              'display '(space :width 1 :rule rail))
                (propertize "▌" 'face '(romacs-jabber-muted romacs-jabber-style-block)))))
    (concat rail (propertize " " 'face 'romacs-jabber-style-block))))

(defun romacs-jabber-chat--format-body-lines (body suffix)
  "Format flush-left BODY lines with lifted code slabs and metadata outside slabs."
  (let* ((code-pfx (romacs-jabber-chat--code-rail))
         (lines (split-string (or body "") "\n"))
         (last-idx (1- (length lines)))
         (idx 0)
         (last-was-code nil)
         (rendered
          (mapconcat
           (lambda (ln)
             (let* ((is-code (get-text-property 0 'romacs-jabber-code-line ln))
                    (is-last (= idx last-idx))
                    (tail (if (and (not is-code) is-last) suffix ""))
                    (line-str (concat (if is-code code-pfx "") ln tail "\n")))
               (when is-last (setq last-was-code is-code))
               (setq idx (1+ idx))
               (when is-code
                 (add-face-text-property (length code-pfx) (length line-str)
                                         'romacs-jabber-style-block t line-str))
               line-str))
           lines "")))
    (if (and last-was-code (not (string-empty-p (string-trim suffix))))
        (concat rendered (string-trim-left suffix) "\n")
      rendered)))

(defun romacs-jabber-chat--msg-has-block-p (msg)
  "Non-nil when non-retracted MSG contains a visual block (fenced code or reactions)."
  (and (hash-table-p msg)
       (not (eq (gethash "retracted" msg) t))
       (or (string-match-p "^```" (or (gethash "body" msg) ""))
           (gethash "reactions" msg))))

(defun romacs-jabber-chat--msg-meta-suffix (msg retracted)
  "Build trailing metadata tags (encryption, thread pill, edited, receipt) for MSG."
  (let* ((enc (gethash "encryption" msg))
         (enc-tag (if (and (stringp enc) (not (string-empty-p enc)))
                      (propertize (format " [%s]" enc) 'face 'romacs-jabber-presence-away)
                    ""))
         (tid (gethash "thread_id" msg))
         (thread-tag (if (and (stringp tid) (not (string-empty-p tid))
                              (not romacs-jabber-chat--thread-id))
                         (concat " "
                                 (propertize (format " #%s " (truncate-string-to-width tid 16 nil nil "…"))
                                             'face 'romacs-jabber-thread-tag))
                       ""))
         (edited-tag (if (and (not retracted) (eq (gethash "edited" msg) t))
                         (propertize " (edited)" 'face 'romacs-jabber-muted)
                       "")))
    (concat enc-tag thread-tag edited-tag (romacs-jabber-look-receipt msg))))

(defun romacs-jabber-chat--format-reply-line (reply-prev)
  "Format the quoted reply preview line for REPLY-PREV, or \"\"."
  (if (not (hash-table-p reply-prev))
      ""
    (concat (propertize
             (format "↳ %s: %s"
                     (or (gethash "sender_nick" reply-prev) "?")
                     (romacs-jabber-look-plain-preview (gethash "body" reply-prev) 68))
             'face 'romacs-jabber-reply-quote)
            "\n")))

(defun romacs-jabber-chat--format-body-block (retracted me-p ts author self-p raw-text styled-body reply-prev meta-suffix)
  "Render the body block of a single chat message."
  (cond
   (retracted
    (romacs-jabber-chat--format-body-lines
     (propertize "message retracted" 'face 'romacs-jabber-retracted) meta-suffix))
   (me-p
    (concat (propertize (romacs-jabber-look-time ts) 'face 'romacs-jabber-timestamp) " "
            (propertize "* " 'face 'romacs-jabber-muted)
            (propertize author 'face (list (romacs-jabber-look-author-face author self-p) 'italic)) " "
            (propertize (substring raw-text 4) 'face 'italic) meta-suffix "\n"))
   (t
    (romacs-jabber-chat--format-body-lines
     (romacs-jabber-chat--strip-reply-fallback (or styled-body raw-text) reply-prev) meta-suffix))))

(defun romacs-jabber-chat--format-message (msg styled-body prev-msg)
  "Format one message hash table MSG flush-left for clean visual wrapping."
  (let* ((id (gethash "id" msg))
         (ts (gethash "timestamp" msg))
         (self-p (equal (gethash "direction" msg) "out"))
         (author (or (gethash "sender_nick" msg) (if self-p "me" (gethash "peer" msg))))
         (same-day (and prev-msg
                        (equal (romacs-jabber-look-date-day ts)
                               (romacs-jabber-look-date-day (gethash "timestamp" prev-msg)))))
         (raw-text (or (gethash "body" msg) ""))
         (retracted (eq (gethash "retracted" msg) t))
         (me-p (and (not retracted) (romacs-jabber-chat--me-action-p raw-text)))
         (prev-has-code (and prev-msg (not (eq (gethash "retracted" prev-msg) t))
                             (string-match-p "^```" (or (gethash "body" prev-msg) ""))))
         (prev-author (and prev-msg (or (gethash "sender_nick" prev-msg)
                                        (if (equal (gethash "direction" prev-msg) "out")
                                            "me" (gethash "peer" prev-msg)))))
         (grouped (and (not me-p) (not prev-has-code) same-day prev-msg
                       (equal author prev-author)
                       (< (- (or ts 0) (or (gethash "timestamp" prev-msg) 0)) 300)))
         (day-banner (if same-day "" (romacs-jabber-chat--day-separator
                                      (romacs-jabber-look-date-day ts) (null prev-msg))))
         (gap (if (or (and (not grouped) prev-msg same-day)
                      (and grouped (romacs-jabber-chat--msg-has-block-p prev-msg)))
                  "\n" ""))
         (header (if (or grouped me-p) "" (romacs-jabber-chat--author-header ts author self-p)))
         (reply-prev (gethash "reply_preview" msg))
         (body-block (romacs-jabber-chat--format-body-block
                      retracted me-p ts author self-p raw-text styled-body reply-prev
                      (romacs-jabber-chat--msg-meta-suffix msg retracted)))
         (span (propertize
                (concat header (romacs-jabber-chat--format-reply-line reply-prev)
                        body-block (romacs-jabber-chat--format-oob msg)
                        (romacs-jabber-chat--format-reactions msg))
                'romacs-jabber-msg-span id)))
    (propertize (concat day-banner gap span) 'romacs-jabber-msg-id id)))

(provide 'romacs-jabber-chat-format)
;;; romacs-jabber-chat-format.el ends here
