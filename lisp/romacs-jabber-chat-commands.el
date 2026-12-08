;;; romacs-jabber-chat-commands.el --- Interactive chat commands & standalone compose  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Author: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Interactive chat transcript commands (reply, jump to reply target, edit,
;; react, retract, upload, history paging, MAM sync, search, info, copy URL,
;; block toggle, buffer truncation, message navigation) and standalone
;; multi-recipient compose mode.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'thingatpt)
(require 'romacs-jabber-rpc)
(require 'romacs-jabber-look)
(require 'romacs-jabber-worker)
(require 'romacs-jabber-composer)
(require 'romacs-jabber-chat-format)
(require 'romacs-jabber-media)
(require 'romacs-jabber-info)

(declare-function romacs-jabber--pick-account "romacs-jabber" (&optional account))
(declare-function romacs-jabber-search "romacs-jabber-search" (query &optional account peer))
(declare-function romacs-jabber-chat--message-at-point "romacs-jabber-chat" ())
(declare-function romacs-jabber-chat--wire-id "romacs-jabber-chat" (msg))
(declare-function romacs-jabber-chat--rpc-callback "romacs-jabber-chat" (action &optional on-error))
(declare-function romacs-jabber-chat--span-bounds-near "romacs-jabber-chat" (pos))
(declare-function romacs-jabber-chat--merge-styled-cache "romacs-jabber-chat" (styled-map &optional msgs))
(declare-function romacs-jabber-chat--set-messages "romacs-jabber-chat" (msgs))
(declare-function romacs-jabber-chat--merge-loaded-messages "romacs-jabber-chat" (loaded existing))
(declare-function romacs-jabber-chat--render-all "romacs-jabber-chat" (buf styled-map &optional scroll-bottom))

(defvar romacs-jabber-backlog-number)
(defvar romacs-jabber-chat--messages)
(defvar romacs-jabber-chat--entry-index)
(defvar romacs-jabber-chat--has-more)
(defvar romacs-jabber-chat--generation)
(defvar romacs-jabber-chat--is-muc-pm)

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
         (preview (format "%s: %s" (or nick (gethash "peer" msg))
                          (romacs-jabber-look-plain-preview (gethash "body" msg)))))
    (unless tid (user-error "Message has no XMPP ID to reply to"))
    (romacs-jabber-composer-open
     (current-buffer)
     (list :mode 'reply :id tid :jid target-jid :preview preview))))

(defun romacs-jabber-chat-goto-reply-target ()
  "Jump point to the message that the message at point replies to."
  (interactive nil romacs-jabber-chat-mode)
  (let* ((msg (romacs-jabber-chat--message-at-point))
         (prev (gethash "reply_preview" msg))
         (target-db-id (and (hash-table-p prev) (gethash "id" prev)))
         (reply-wire (gethash "reply_to_id" msg))
         (target-entry
          (or (and target-db-id (gethash target-db-id romacs-jabber-chat--entry-index))
              (and reply-wire
                   (cl-loop for m in romacs-jabber-chat--messages
                            when (or (equal (gethash "server_id" m) reply-wire)
                                     (equal (gethash "origin_id" m) reply-wire)
                                     (equal (gethash "stanza_id" m) reply-wire))
                            return (gethash (gethash "id" m) romacs-jabber-chat--entry-index))))))
    (if-let* ((mk (and target-entry (aref target-entry 2)))
              (pos (and (markerp mk) (marker-position mk))))
        (progn (push-mark) (goto-char pos))
      (user-error "Reply target is not loaded in this buffer"))))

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
           (ctx (list :mode 'edit :id tid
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
                  (list "👍" "❤️" "🔥" "😂" "👀" "🎉" "👎" clear-opt) nil nil)))
      (unless (string-empty-p (string-trim pick))
        (romacs-jabber-rpc-request
         "messages.react"
         (romacs-jabber-rpc-object
          "account" romacs-jabber-chat--account "peer" romacs-jabber-chat--peer
          "type" romacs-jabber-chat--type "target_id" tid
          "is_muc_pm" (if romacs-jabber-chat--is-muc-pm t :omit)
          "emojis" (if (equal pick clear-opt) [] (vector (string-trim pick))))
         (romacs-jabber-chat--rpc-callback "Reaction"))))))

(defun romacs-jabber-chat-retract ()
  "Retract (or moderate in MUC) the message at point."
  (interactive nil romacs-jabber-chat-mode)
  (let* ((msg (romacs-jabber-chat--message-at-point))
         (tid (romacs-jabber-chat--wire-id msg)))
    (unless tid (user-error "Message has no XMPP ID"))
    (when (yes-or-no-p "Retract this message? ")
      (let* ((moderate-p (and (equal romacs-jabber-chat--type "groupchat")
                              (not (equal (gethash "direction" msg) "out"))))
             (reason (when moderate-p (read-string "Moderation reason (optional): "))))
        (romacs-jabber-rpc-request
         "messages.retract"
         (romacs-jabber-rpc-object
          "account" romacs-jabber-chat--account "peer" romacs-jabber-chat--peer
          "type" romacs-jabber-chat--type "target_id" tid
          "is_muc_pm" (if romacs-jabber-chat--is-muc-pm t :omit)
          "moderate" (if moderate-p t :omit)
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
         (first-id (and romacs-jabber-chat--messages (gethash "id" (car romacs-jabber-chat--messages)))))
    (if (and first-id romacs-jabber-chat--has-more)
        (let ((gen romacs-jabber-chat--generation))
          (romacs-jabber-rpc-request
           "messages.list"
           (romacs-jabber-rpc-object
            "account" romacs-jabber-chat--account "peer" romacs-jabber-chat--peer
            "thread_id" (or romacs-jabber-chat--thread-id :omit)
            "before_id" first-id "limit" romacs-jabber-backlog-number)
           (lambda (res err)
             (cond
              (err (message "Failed to load older messages: %s" (romacs-jabber-rpc-error-message err)))
              ((and res (buffer-live-p buf) (= gen (buffer-local-value 'romacs-jabber-chat--generation buf)))
               (let ((older (gethash "messages" res))
                     (has-more (eq (gethash "has_more" res) t)))
                 (romacs-jabber-worker-style-batch
                  older
                  (lambda (styled-older)
                    (when (and (buffer-live-p buf) (= gen (buffer-local-value 'romacs-jabber-chat--generation buf)))
                      (with-current-buffer buf
                        (setq romacs-jabber-chat--has-more has-more)
                        (romacs-jabber-chat--merge-styled-cache styled-older older)
                        (romacs-jabber-chat--set-messages
                         (romacs-jabber-chat--merge-loaded-messages older romacs-jabber-chat--messages)))
                      (romacs-jabber-chat--render-all buf nil))))))))))
      (romacs-jabber-chat-sync-mam "backfill"))))

(defun romacs-jabber-chat-sync-mam (&optional direction)
  "Trigger background XEP-0313 MAM archive sync (or \"backfill\") for this chat."
  (interactive nil romacs-jabber-chat-mode)
  (let ((buf (current-buffer)))
    (setq romacs-jabber-chat--mam-syncing t)
    (force-mode-line-update)
    (romacs-jabber-rpc-request
     "mam.sync"
     (romacs-jabber-rpc-object
      "account" romacs-jabber-chat--account "peer" romacs-jabber-chat--peer
      "direction" (or direction :omit) "max" 100)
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
  "Open the aggregate entity info buffer for this peer or room."
  (interactive nil romacs-jabber-chat-mode)
  (romacs-jabber-get-info romacs-jabber-chat--peer romacs-jabber-chat--account))

(defun romacs-jabber-chat-copy-url ()
  "Copy the URL at point (or first URL in the message at point) to the kill ring."
  (interactive nil romacs-jabber-chat-mode)
  (let ((url (or (thing-at-point 'url t)
                 (car (romacs-jabber-media-extract-urls (romacs-jabber-chat--message-at-point))))))
    (unless url (user-error "No URL at point or in current message"))
    (kill-new url)
    (message "Copied URL: %s" url)))

(defun romacs-jabber-chat-toggle-block ()
  "Toggle XEP-0191 block status for the current chat peer."
  (interactive nil romacs-jabber-chat-mode)
  (let ((acc romacs-jabber-chat--account)
        (peer romacs-jabber-chat--peer))
    (romacs-jabber-rpc-request
     "blocking.list" (romacs-jabber-rpc-object "account" acc)
     (lambda (res err)
       (if err
           (message "Blocklist check failed: %s" (romacs-jabber-rpc-error-message err))
         (let* ((blocked (member peer (gethash "blocked" res)))
                (method (if blocked "blocking.unblock" "blocking.block"))
                (verb (if blocked "Unblock" "Block")))
           (when (yes-or-no-p (format "%s %s? " verb peer))
             (romacs-jabber-rpc-request
              method (romacs-jabber-rpc-object "account" acc "jid" peer)
              (lambda (_r e)
                (if e (message "%s failed: %s" verb (romacs-jabber-rpc-error-message e))
                  (message "%sed %s" verb peer)))))))))))

(defun romacs-jabber-chat-truncate-top (&optional keep)
  "Keep only the latest KEEP (default `romacs-jabber-backlog-number') rendered messages."
  (interactive "P" romacs-jabber-chat-mode)
  (let* ((n (if (numberp keep) keep romacs-jabber-backlog-number))
         (total (length romacs-jabber-chat--messages)))
    (when (> total n)
      (setq romacs-jabber-chat--has-more t)
      (romacs-jabber-chat--set-messages (nthcdr (- total n) romacs-jabber-chat--messages))
      (romacs-jabber-chat--render-all (current-buffer) nil t)
      (message "Truncated %d older messages from view" (- total n)))))

(defun romacs-jabber-chat-next-message ()
  "Move point to the next message in the transcript."
  (interactive nil romacs-jabber-chat-mode)
  (let* ((cur (get-text-property (point) 'romacs-jabber-msg-span))
         (pos (next-single-property-change (point) 'romacs-jabber-msg-span)))
    (while (and pos (or (null (get-text-property pos 'romacs-jabber-msg-span))
                        (eql (get-text-property pos 'romacs-jabber-msg-span) cur)))
      (setq pos (next-single-property-change pos 'romacs-jabber-msg-span)))
    (when pos (goto-char pos))))

(defun romacs-jabber-chat-prev-message ()
  "Move point to the start of the previous message in the transcript (O(1))."
  (interactive nil romacs-jabber-chat-mode)
  (let* ((cur-bounds (romacs-jabber-chat--span-bounds-near (point)))
         (pos (if cur-bounds (cadr cur-bounds) (point))))
    (while (and (> pos (point-min))
                (null (get-text-property (1- pos) 'romacs-jabber-msg-span)))
      (setq pos (or (previous-single-property-change pos 'romacs-jabber-msg-span) (point-min))))
    (when (> pos (point-min))
      (when-let* ((prev-bounds (romacs-jabber-chat--span-bounds-near (1- pos))))
        (goto-char (cadr prev-bounds))))))

;;; Standalone multi-recipient compose buffer

(defvar-local romacs-jabber-compose--account nil)
(defvar-local romacs-jabber-compose--recipients nil)
(defvar-local romacs-jabber-compose--subject nil)

(defvar-keymap romacs-jabber-compose-mode-map
  :doc "Keymap for standalone `romacs-jabber-compose-mode'."
  "C-c C-c" #'romacs-jabber-compose-send
  "C-c C-k" #'kill-current-buffer
  "C-c C-r" #'romacs-jabber-compose-edit-recipients
  "C-c C-s" #'romacs-jabber-compose-edit-subject)

(define-derived-mode romacs-jabber-compose-mode text-mode "Jabber-Compose-Msg"
  "Compose a standalone XMPP message with subject and one or more recipients."
  (setq-local header-line-format
              '(:eval (format "  To: %s · Subject: %s · C-c C-c send  C-c C-r recipients  C-c C-s subject"
                              (string-join (or romacs-jabber-compose--recipients nil) ", ")
                              (or romacs-jabber-compose--subject "(none)")))))

(defun romacs-jabber-compose-edit-recipients ()
  "Edit comma-separated recipients for this standalone message."
  (interactive nil romacs-jabber-compose-mode)
  (let ((raw (read-string "Recipients (comma-separated JIDs): "
                          (string-join romacs-jabber-compose--recipients ", "))))
    (setq romacs-jabber-compose--recipients
          (cl-remove-if #'string-empty-p (mapcar #'string-trim (split-string raw ","))))
    (force-mode-line-update)))

(defun romacs-jabber-compose-edit-subject ()
  "Edit subject for this standalone message."
  (interactive nil romacs-jabber-compose-mode)
  (setq romacs-jabber-compose--subject (read-string "Subject: " (or romacs-jabber-compose--subject "")))
  (force-mode-line-update))

(defun romacs-jabber-compose-send ()
  "Send the standalone message to all configured recipients, keeping failed ones."
  (interactive nil romacs-jabber-compose-mode)
  (unless romacs-jabber-compose--recipients
    (user-error "Add at least one recipient with C-c C-r"))
  (let ((buf (current-buffer))
        (body (string-trim (buffer-string)))
        (acc romacs-jabber-compose--account)
        (subj romacs-jabber-compose--subject)
        (recips (copy-sequence romacs-jabber-compose--recipients)))
    (when (string-empty-p body)
      (user-error "Message body is empty"))
    (let ((remaining (length recips))
          (failed nil)
          (succeeded-jids nil)
          (persist-warned nil)
          (succeeded 0))
      (dolist (jid recips)
        (let ((target jid))
          (romacs-jabber-rpc-request
           "messages.send"
           (romacs-jabber-rpc-object
            "account" acc "peer" target "type" "normal" "body" body
            "subject" (if (and subj (not (string-empty-p subj))) subj :omit))
           (lambda (_res err)
             (cond
              ((null err)
               (push target succeeded-jids)
               (cl-incf succeeded))
              ((equal (romacs-jabber-rpc-error-kind err) "sent_persist_failed")
               (push target succeeded-jids)
               (push target persist-warned)
               (cl-incf succeeded))
              (t
               (push (cons target (romacs-jabber-rpc-error-message err)) failed)))
             (cl-decf remaining)
             (when (= remaining 0)
               (romacs-jabber-compose--finish-send
                buf body subj recips succeeded succeeded-jids
                (nreverse failed) (nreverse persist-warned)))))))
      (message "Sending to %d recipient(s)…" (length recips)))))

(defun romacs-jabber-compose--finish-send (buf body subj recips succeeded succeeded-jids failed &optional persist-warned)
  "Finalize standalone compose send in BUF without discarding concurrent user edits.
Recipients in PERSIST-WARNED were delivered on the wire and are not retried."
  (let ((warn-suffix (if persist-warned
                         (format "; local history save failed for %s"
                                 (string-join persist-warned ", "))
                       "")))
    (if (null failed)
        (if (and (buffer-live-p buf)
                 (with-current-buffer buf
                   (and (equal (string-trim (buffer-string)) body)
                        (equal romacs-jabber-compose--subject subj)
                        (equal romacs-jabber-compose--recipients recips))))
            (progn
              (message "Sent message to %d recipient(s)%s" succeeded warn-suffix)
              (kill-buffer buf))
          (message "Sent message to %d recipient(s)%s (edited draft preserved)" succeeded warn-suffix))
      (let ((bad-jids (mapcar #'car failed)))
        (when (buffer-live-p buf)
          (with-current-buffer buf
            (setq romacs-jabber-compose--recipients
                  (cl-remove-if (lambda (r) (member r succeeded-jids))
                                romacs-jabber-compose--recipients))
            (force-mode-line-update)))
        (message "Sent to %d; failed for %s%s (draft preserved)"
                 succeeded (string-join bad-jids ", ") warn-suffix)))))

;;;###autoload
(defun romacs-jabber-compose (recipients &optional subject account)
  "Open a standalone message compose buffer for RECIPIENTS with optional SUBJECT."
  (interactive "sRecipients (comma-separated JIDs): \nsSubject (optional): ")
  (let ((acc (romacs-jabber--pick-account account))
        (buf (generate-new-buffer "*jabber-compose*")))
    (with-current-buffer buf
      (romacs-jabber-compose-mode)
      (setq romacs-jabber-compose--account acc
            romacs-jabber-compose--recipients
            (cl-remove-if #'string-empty-p (mapcar #'string-trim (split-string recipients ",")))
            romacs-jabber-compose--subject (unless (string-empty-p (or subject "")) subject)))
    (pop-to-buffer buf)
    buf))

(provide 'romacs-jabber-chat-commands)
;;; romacs-jabber-chat-commands.el ends here
