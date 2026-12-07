;;; romacs-jabber-composer.el --- Floating glass composer for romacs-jabber  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Author: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Minimal window-anchored floating glass message composer built on Romacs's
;; `romacs-input-session' (lisp/ui/romacs-input.el).  Shows only the input box
;; in normal send mode, a single-line context strip for reply/edit, collapses
;; non-empty drafts to a pill on ESC/C-g, supports MUC nick completion, and
;; emits debounced XEP-0085 typing indicators.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'romacs-input)
(require 'romacs-jabber-rpc)
(require 'romacs-jabber-look)

(declare-function romacs-jabber-chat-send "romacs-jabber-chat" (buffer text &optional context on-result))
(declare-function romacs-jabber-chat--rpc-callback "romacs-jabber-chat" (action &optional on-error))
(declare-function romacs-jabber-chat-participants "romacs-jabber-chat" (buffer))
(declare-function romacs-jabber-chat-menu "romacs-jabber-chat" ())

(defvar-local romacs-jabber-composer--chat nil
  "Owning `romacs-jabber-chat-mode' buffer for this composer buffer.")

(defvar-local romacs-jabber-composer--context nil
  "Active compose context plist: (:mode send|reply|edit :id ID :jid JID :preview STR :oob-url URL).")

(defvar-local romacs-jabber-composer--stashed-draft nil
  "Stashed send-mode draft text preserved across temporary edit/reply sessions.")

(defvar-local romacs-jabber-composer--session nil
  "The `romacs-input-session' owned by a chat buffer.")

(defvar-local romacs-jabber-composer--buffer nil
  "Companion composer buffer owned by a chat buffer.")

(defvar-local romacs-jabber-composer--typing-timer nil
  "Debounce timer sending `paused' chatstate after user stops typing.")

(defvar-local romacs-jabber-composer--composing-p nil
  "Non-nil while `composing' chatstate has been announced to the peer.")

(defvar-keymap romacs-jabber-composer-mode-map
  :doc "Keymap for `romacs-jabber-composer-mode'."
  "RET" #'romacs-jabber-composer-submit
  "C-c C-c" #'romacs-jabber-composer-submit
  "S-<return>" #'newline
  "M-<return>" #'newline
  "C-j" #'newline
  "TAB" #'completion-at-point
  "<escape>" #'romacs-jabber-composer-dismiss
  "C-g" #'romacs-jabber-composer-dismiss
  "<remap> <other-window>" #'romacs-jabber-composer-other-window
  "C-c C-k" #'romacs-jabber-composer-clear
  "C-c C-o" #'romacs-jabber-composer-chat-menu)

(define-derived-mode romacs-jabber-composer-mode text-mode "Jabber-Compose"
  "Major mode for the floating `romacs-jabber' message composer."
  (setq-local truncate-lines nil
              word-wrap t
              mode-line-format nil
              header-line-format nil
              cursor-type '(bar . 2)
              left-margin-width 1
              right-margin-width 1
              completion-at-point-functions
              (cons #'romacs-jabber-composer--nick-capf completion-at-point-functions))
  (face-remap-add-relative 'default 'romacs-input-surface)
  (face-remap-add-relative 'header-line 'romacs-input-header)
  (romacs-layer-wrap-words (current-buffer))
  (display-line-numbers-mode -1)
  (add-hook 'after-change-functions #'romacs-jabber-composer--on-edit nil t))

(defun romacs-jabber-composer--nick-capf ()
  "Complete MUC participant nicknames at point inside the composer."
  (when (and (buffer-live-p romacs-jabber-composer--chat)
             (fboundp 'romacs-jabber-chat-participants))
    (when-let* ((parts (romacs-jabber-chat-participants romacs-jabber-composer--chat))
                (end (point))
                (beg (save-excursion
                       (skip-chars-backward "^ \t\n@")
                       (point)))
                ((> end beg)))
      (let* ((at-start (= beg (point-min)))
             (after-at (and (> beg (point-min)) (eq (char-before beg) ?@)))
             (suffix (if (and at-start (not after-at)) ": " " ")))
        (list beg end parts
              :exclusive 'no
              :exit-function (lambda (_s status)
                               (when (eq status 'finished) (insert suffix))))))))

(defun romacs-jabber-composer--send-chatstate (chat state)
  "Send XEP-0085 chatstate STATE for CHAT buffer if connected."
  (when (buffer-live-p chat)
    (let ((acc (buffer-local-value 'romacs-jabber-chat--account chat))
          (peer (buffer-local-value 'romacs-jabber-chat--peer chat))
          (type (buffer-local-value 'romacs-jabber-chat--type chat)))
      (when (and acc peer (romacs-jabber-rpc-connected-p))
        (romacs-jabber-rpc-request
         "chatstate.send"
         (romacs-jabber-rpc-object "account" acc "peer" peer "type" (or type "chat") "state" state))))))

(defun romacs-jabber-composer--cancel-typing ()
  "Clear local typing state and cancel debounce timer without sending stanzas."
  (setq romacs-jabber-composer--composing-p nil)
  (when romacs-jabber-composer--typing-timer
    (cancel-timer romacs-jabber-composer--typing-timer)
    (setq romacs-jabber-composer--typing-timer nil)))

(defun romacs-jabber-composer--on-edit (_beg _end _len)
  "Announce `composing' chatstate and schedule `paused' debounce."
  (when-let* ((chat romacs-jabber-composer--chat)
              ((buffer-live-p chat)))
    (when romacs-jabber-composer--typing-timer
      (cancel-timer romacs-jabber-composer--typing-timer)
      (setq romacs-jabber-composer--typing-timer nil))
    (let ((non-empty (> (length (string-trim (buffer-string))) 0)))
      (cond
       ((and non-empty (not romacs-jabber-composer--composing-p))
        (setq romacs-jabber-composer--composing-p t)
        (romacs-jabber-composer--send-chatstate chat "composing"))
       ((and (not non-empty) romacs-jabber-composer--composing-p)
        (setq romacs-jabber-composer--composing-p nil)
        (romacs-jabber-composer--send-chatstate chat "paused")))
      (when non-empty
        (let ((comp (current-buffer)))
          (setq romacs-jabber-composer--typing-timer
                (run-at-time 4.0 nil
                             (lambda ()
                               (when (buffer-live-p comp)
                                 (with-current-buffer comp
                                   (setq romacs-jabber-composer--typing-timer nil)
                                   (when romacs-jabber-composer--composing-p
                                     (setq romacs-jabber-composer--composing-p nil)
                                     (romacs-jabber-composer--send-chatstate chat "paused"))))))))))))

(defun romacs-jabber-composer--header (chat width)
  "Format seamless 1-line context header for reply/edit mode in CHAT at WIDTH."
  (let* ((comp (and (buffer-live-p chat) (buffer-local-value 'romacs-jabber-composer--buffer chat)))
         (ctx (and (buffer-live-p comp) (buffer-local-value 'romacs-jabber-composer--context comp)))
         (mode (plist-get ctx :mode))
         (left (pcase mode
                 ('reply
                  (propertize
                   (format "↳ %s"
                           (truncate-string-to-width
                            (replace-regexp-in-string "[\r\n]+" " " (or (plist-get ctx :preview) ""))
                            (max 24 (- width 8)) nil nil "…"))
                   'face '(romacs-jabber-reply-quote romacs-input-header)))
                 ('edit
                  (let* ((prev (plist-get ctx :preview))
                         (cur (and (buffer-live-p comp)
                                   (string-trim (with-current-buffer comp (buffer-string)))))
                         (show-prev (and (stringp prev)
                                         (not (string-empty-p prev))
                                         (not (equal prev cur)))))
                    (propertize
                     (if show-prev
                         (format "Editing: %s"
                                 (truncate-string-to-width
                                  (replace-regexp-in-string "[\r\n]+" " " prev)
                                  (max 20 (- width 14)) nil nil "…"))
                       "Editing message")
                     'face '(romacs-jabber-reply-quote romacs-input-header))))
                 (_ ""))))
    (romacs-input-format-header left "" width)))

(defun romacs-jabber-composer--sync-header (session chat context)
  "Enable SESSION's 1-line header only for reply/edit CONTEXT; pure input otherwise."
  (let ((needs-header (memq (plist-get context :mode) '(reply edit)))
        (comp (romacs-input-session-buffer session)))
    (setf (romacs-input-session-header-fn session)
          (when needs-header
            (lambda (w) (romacs-jabber-composer--header chat w))))
    (when (buffer-live-p comp)
      (with-current-buffer comp
        (setq-local mode-line-format nil)
        (unless needs-header
          (setq-local header-line-format nil))))))

(defun romacs-jabber-composer--pill (chat)
  "Return (LABEL . RIM) for CHAT's collapsed draft pill, or nil when empty."
  (when-let* ((comp (and (buffer-live-p chat)
                         (buffer-local-value 'romacs-jabber-composer--buffer chat)))
              ((buffer-live-p comp)))
    (let ((len (length (string-trim (with-current-buffer comp (buffer-string))))))
      (when (> len 0)
        (cons (format "Draft (%d)" len) nil)))))

(defun romacs-jabber-composer--ensure-session (chat)
  "Return CHAT's live `romacs-input-session', creating it once."
  (with-current-buffer chat
    (let ((s romacs-jabber-composer--session))
      (if (and (romacs-input-session-p s)
               (not (romacs-input-session-destroyed-p s))
               (buffer-live-p (romacs-input-session-buffer s)))
          s
        (let* ((peer (or romacs-jabber-chat--peer (buffer-name chat)))
               (comp (if (buffer-live-p romacs-jabber-composer--buffer)
                         romacs-jabber-composer--buffer
                       (generate-new-buffer (format " *jabber-compose:%s*" peer)))))
          (with-current-buffer comp
            (romacs-jabber-composer-mode)
            (setq-local romacs-jabber-composer--chat chat))
          (setq romacs-jabber-composer--buffer comp)
          (add-hook 'kill-buffer-hook #'romacs-jabber-composer--chat-killed nil t)
          (setq romacs-jabber-composer--session
                (romacs-input-create
                 :owner chat
                 :buffer comp
                 :min-lines 1
                 :max-lines 8
                 :align 'left
                 :side-inset 16 :bottom-inset 22 :top-inset 12
                 :placeholder "Message…"
                 :header-fn nil
                 :pill-fn (lambda () (romacs-jabber-composer--pill chat))
                 :on-pill-click (lambda (_s win)
                                  (romacs-jabber-composer-open chat '(:restore t) nil win)))))))))

(defun romacs-jabber-composer--chat-killed ()
  "Destroy this chat buffer's composer session and companion buffer."
  (when (romacs-input-session-p romacs-jabber-composer--session)
    (romacs-input-destroy romacs-jabber-composer--session)
    (setq romacs-jabber-composer--session nil))
  (when (buffer-live-p romacs-jabber-composer--buffer)
    (kill-buffer romacs-jabber-composer--buffer)
    (setq romacs-jabber-composer--buffer nil)))

(defun romacs-jabber-composer--erase-quietly (session)
  "Clear composer buffer text without triggering spurious chatstate hooks."
  (let ((inhibit-modification-hooks t))
    (erase-buffer))
  (when session
    (romacs-input-sync-placeholder
     (current-buffer)
     (romacs-input-session-placeholder-ov session)
     (romacs-input-session-placeholder session))))

(defun romacs-jabber-composer--restore-or-clear (session)
  "Restore any stashed send draft or erase quietly, syncing SESSION placeholder."
  (let ((stash romacs-jabber-composer--stashed-draft)
        (inhibit-modification-hooks t))
    (setq romacs-jabber-composer--stashed-draft nil)
    (erase-buffer)
    (when (and (stringp stash) (not (string-empty-p stash)))
      (insert stash)))
  (when session
    (romacs-input-sync-placeholder
     (current-buffer)
     (romacs-input-session-placeholder-ov session)
     (romacs-input-session-placeholder session))))

(defun romacs-jabber-composer--ensure-clearance (chat win session)
  "Lift CHAT's window start in WIN when the last message sits behind SESSION."
  (when (and (buffer-live-p chat) (window-live-p win)
             (eq (window-buffer win) chat))
    (with-current-buffer chat
      (let* ((end-pos (if (and (boundp 'romacs-jabber-chat--end-marker)
                               (markerp romacs-jabber-chat--end-marker))
                          (marker-position romacs-jabber-chat--end-marker)
                        (point-max)))
             (comp (romacs-input-session-buffer session))
             (input-lines (if (buffer-live-p comp)
                              (max 1 (with-current-buffer comp
                                       (count-lines (point-min) (point-max))))
                            1))
             (cover (+ input-lines
                       (if (romacs-input-session-header-fn session) 1 0)
                       3))
             (avail (max 4 (- (window-body-height win) cover)))
             (used (count-screen-lines (window-start win) end-pos nil win))
             (overflow (- used avail)))
        (when (> overflow 0)
          (save-excursion
            (goto-char (window-start win))
            (vertical-motion overflow win)
            (when (<= (point) (window-point win))
              (set-window-start win (point) t))))))))

(defun romacs-jabber-composer--strip-transient-keys (ctx)
  "Return a copy of compose context CTX with one-shot `:append' removed."
  (let ((copy (copy-sequence (or ctx '(:mode send)))))
    (cl-remf copy :append)
    copy))

(defun romacs-jabber-composer--apply-open-state (comp context &optional initial-text session)
  "Update composer buffer COMP for CONTEXT and INITIAL-TEXT, preserving drafts.
When CONTEXT includes `:append t', appends INITIAL-TEXT to any existing draft
without erasing it.  Never silently discards a non-empty unsent reply or edit."
  (let* ((restore-p (plist-get context :restore))
         (append-p (plist-get context :append))
         (new-ctx (romacs-jabber-composer--strip-transient-keys context))
         (new-mode (or (plist-get new-ctx :mode) 'send)))
    (with-current-buffer comp
      (let* ((prev-mode (or (plist-get romacs-jabber-composer--context :mode) 'send))
             (cur-text (buffer-string))
             (has-text (not (string-empty-p (string-trim cur-text))))
             ;; Plain `send' open (i/RET) while an unsent reply/edit draft exists resumes it.
             (resume-submode (and (not restore-p) (not append-p) (not initial-text)
                                  (memq prev-mode '(edit reply))
                                  (eq new-mode 'send)
                                  has-text)))
        (if (and restore-p initial-text)
            (let ((inhibit-modification-hooks t))
              (goto-char (point-max))
              (insert initial-text))
          (unless (or restore-p resume-submode)
            (let ((submode-switching
                   (and (memq prev-mode '(edit reply))
                        (memq new-mode '(edit reply))
                        (or (not (eq new-mode prev-mode))
                            (not (equal (plist-get new-ctx :id)
                                        (plist-get romacs-jabber-composer--context :id)))))))
              (when (and (eq prev-mode 'send)
                         (memq new-mode '(edit reply)))
                (when has-text
                  (setq romacs-jabber-composer--stashed-draft cur-text))
                (unless append-p
                  (let ((inhibit-modification-hooks t)) (erase-buffer))))
              (when (and submode-switching (not append-p))
                (when has-text
                  (kill-new cur-text)
                  (message "Previous unsent %s draft copied to kill ring" prev-mode))
                (let ((inhibit-modification-hooks t)) (erase-buffer)))
              (cond
               ((and append-p initial-text)
                (let ((inhibit-modification-hooks t)
                      (cur (string-trim-right (buffer-string))))
                  (goto-char (point-max))
                  (unless (string-empty-p cur)
                    (delete-region (point-min) (point-max))
                    (insert cur "\n"))
                  (insert initial-text)))
               (initial-text
                (let ((inhibit-modification-hooks t))
                  (erase-buffer)
                  (insert initial-text)))
               ((and (memq prev-mode '(edit reply)) (eq new-mode 'send))
                (romacs-jabber-composer--restore-or-clear session)))
              (setq romacs-jabber-composer--context new-ctx))))
        (when session
          (romacs-input-sync-placeholder
           comp
           (romacs-input-session-placeholder-ov session)
           (romacs-input-session-placeholder session)))))))

(defun romacs-jabber-composer-type (chat text &optional window)
  "Open CHAT's floating composer (keeping any active draft/submode) and insert TEXT."
  (if (and (not noninteractive) (display-graphic-p))
      (let* ((session (romacs-jabber-composer--ensure-session chat))
             (comp (romacs-input-session-buffer session))
             (win (or window (get-buffer-window chat t) (selected-window))))
        (romacs-jabber-composer--sync-header
         session chat (buffer-local-value 'romacs-jabber-composer--context comp))
        (romacs-jabber-composer--ensure-clearance chat win session)
        (romacs-input-open session win text)
        (romacs-input-fit session win t)
        (romacs-input-refresh-header session))
    (romacs-jabber-composer-open chat '(:restore t) text window)))

(defun romacs-jabber-composer-other-window (count)
  "Cycle windows on the root frame from inside the floating composer."
  (interactive "p" romacs-jabber-composer-mode)
  (if-let* ((s (and (fboundp 'romacs-input-buffer-session)
                    (romacs-input-buffer-session))))
      (romacs-input-other-window s count)
    (other-window count)))

(defun romacs-jabber-composer-open (chat &optional context initial-text window)
  "Open CHAT's floating composer with CONTEXT plist and optional INITIAL-TEXT."
  (if (and (not noninteractive) (display-graphic-p))
      (let* ((session (romacs-jabber-composer--ensure-session chat))
             (comp (romacs-input-session-buffer session)))
        (romacs-jabber-composer--apply-open-state comp context initial-text session)
        (romacs-jabber-composer--sync-header
         session chat (buffer-local-value 'romacs-jabber-composer--context comp))
        (let ((win (or window (get-buffer-window chat t) (selected-window))))
          (romacs-jabber-composer--ensure-clearance chat win session)
          (romacs-input-open session win)
          (romacs-input-fit session win t)
          (romacs-input-refresh-header session)))
    (let* ((prompt (pcase (plist-get context :mode)
                     ('reply (format "Reply (%s): " (or (plist-get context :preview) "")))
                     ('edit "Edit message: ")
                     (_ (format "Message %s: " (buffer-local-value 'romacs-jabber-chat--peer chat)))))
           (text (read-string prompt initial-text)))
      (unless (string-empty-p (string-trim text))
        (romacs-jabber-chat-send chat text context (romacs-jabber-chat--rpc-callback "Send"))))))

(defun romacs-jabber-composer--with-oob-url (ctx url)
  "Return a copy of compose context CTX with `:oob-url' URL and `:append' t."
  (let ((copy (copy-sequence (or ctx '(:mode send)))))
    (setq copy (plist-put copy :oob-url url)
          copy (plist-put copy :append t))
    copy))

(defun romacs-jabber-composer--sanitize-submit-context (ctx text)
  "Return CTX for sending TEXT, dropping `:oob-url' if the user removed it."
  (let ((oob (plist-get ctx :oob-url)))
    (if (and (stringp oob) (not (string-search oob text)))
        (let ((copy (copy-sequence ctx)))
          (plist-put copy :oob-url nil))
      ctx)))

(defun romacs-jabber-composer-insert-url (chat url)
  "Append uploaded URL into CHAT's composer draft without dropping reply/edit context."
  (let* ((comp (and (buffer-live-p chat)
                    (buffer-local-value 'romacs-jabber-composer--buffer chat)))
         (cur-ctx (and (buffer-live-p comp)
                       (buffer-local-value 'romacs-jabber-composer--context comp))))
    (romacs-jabber-composer-open chat (romacs-jabber-composer--with-oob-url cur-ctx url) url)))

(defun romacs-jabber-composer--handle-send-error (comp chat ctx text was-submode err)
  "Recover failed TEXT and CTX into COMP for CHAT on RPC ERR without losing drafts.
Never hijacks an active reply or edit session and never overwrites a saved stash."
  (kill-new text)
  (let ((err-str (romacs-jabber-rpc-error-message err)))
    (if (and (buffer-live-p comp) (buffer-live-p chat))
        (let* ((cur-ctx (buffer-local-value 'romacs-jabber-composer--context comp))
               (cur-mode (plist-get cur-ctx :mode))
               (in-submode (memq cur-mode '(reply edit)))
               (same-submode (and was-submode in-submode
                                  (eq cur-mode (plist-get ctx :mode))
                                  (equal (plist-get cur-ctx :id) (plist-get ctx :id)))))
          (cond
           ((and (not was-submode) in-submode)
            (with-current-buffer comp
              (let ((existing romacs-jabber-composer--stashed-draft))
                (setq romacs-jabber-composer--stashed-draft
                      (if (and (stringp existing) (not (string-empty-p (string-trim existing))))
                          (concat text "\n\n" existing)
                        text))))
            (message "Send failed: %s (saved to send draft)" err-str))
           ((and was-submode in-submode (not same-submode))
            (message "Send failed: %s (copied to kill ring; active draft preserved)" err-str))
           (t
            (message "Send failed: %s (draft restored)" err-str)
            (let ((restored-text text))
              (with-current-buffer comp
                (let ((cur (string-trim (buffer-string))))
                  (when (and (not (string-empty-p cur))
                             (not (equal cur text)))
                    (if was-submode
                        (let ((existing romacs-jabber-composer--stashed-draft))
                          (setq romacs-jabber-composer--stashed-draft
                                (if (and (stringp existing) (not (string-empty-p (string-trim existing))))
                                    existing
                                  cur)))
                      (setq restored-text (concat text "\n\n" cur))))))
              (if (and (not noninteractive) (display-graphic-p))
                  (romacs-jabber-composer-open chat ctx restored-text)
                (romacs-jabber-composer--apply-open-state comp ctx restored-text))))))
      (message "Send failed: %s (copied to kill ring)" err-str))))

(defun romacs-jabber-composer-submit ()
  "Send the current composer draft to its owning chat buffer."
  (interactive nil romacs-jabber-composer-mode)
  (let* ((comp (current-buffer))
         (chat romacs-jabber-composer--chat)
         (text (string-trim (buffer-string)))
         (ctx (romacs-jabber-composer--sanitize-submit-context
               romacs-jabber-composer--context text)))
    (when (and (buffer-live-p chat) (not (string-empty-p text)))
      (romacs-jabber-composer--cancel-typing)
      (let ((s (buffer-local-value 'romacs-jabber-composer--session chat))
            (was-submode (memq (plist-get ctx :mode) '(edit reply))))
        (romacs-jabber-chat-send
         chat text ctx
         (lambda (_res err)
           (when err
             (romacs-jabber-composer--handle-send-error comp chat ctx text was-submode err))))
        (setq romacs-jabber-composer--context '(:mode send))
        (if was-submode
            (romacs-jabber-composer--restore-or-clear s)
          (romacs-jabber-composer--erase-quietly s))
        (when s
          (romacs-jabber-composer--sync-header s chat '(:mode send))
          (romacs-input-hide s t))))))

(defun romacs-jabber-composer-clear ()
  "Clear the current composer draft and reset reply/edit context."
  (interactive nil romacs-jabber-composer-mode)
  (romacs-jabber-composer--cancel-typing)
  (let ((was-submode (memq (plist-get romacs-jabber-composer--context :mode) '(edit reply)))
        (s (and (buffer-live-p romacs-jabber-composer--chat)
                (buffer-local-value 'romacs-jabber-composer--session romacs-jabber-composer--chat))))
    (setq romacs-jabber-composer--context '(:mode send))
    (if was-submode
        (romacs-jabber-composer--restore-or-clear s)
      (setq romacs-jabber-composer--stashed-draft nil)
      (romacs-jabber-composer--erase-quietly s)))
  (romacs-jabber-composer-dismiss))

(defun romacs-jabber-composer-dismiss ()
  "Hide the floating composer, collapsing to a draft pill if non-empty."
  (interactive nil romacs-jabber-composer-mode)
  (when-let* ((chat romacs-jabber-composer--chat)
              ((buffer-live-p chat))
              (s (buffer-local-value 'romacs-jabber-composer--session chat)))
    (romacs-input-hide s t)))

(defun romacs-jabber-composer-chat-menu ()
  "Open the owning chat buffer's actions popup."
  (interactive nil romacs-jabber-composer-mode)
  (when-let* ((chat romacs-jabber-composer--chat)
              ((buffer-live-p chat)))
    (romacs-jabber-composer-dismiss)
    (with-current-buffer chat
      (romacs-jabber-chat-menu))))

(provide 'romacs-jabber-composer)
;;; romacs-jabber-composer.el ends here
