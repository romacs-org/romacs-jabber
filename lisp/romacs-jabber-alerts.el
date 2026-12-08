;;; romacs-jabber-alerts.el --- Alert hooks, notifications & mode-line activity  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Author: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Extensible alert hook pipeline (1:1 messages, MUC mentions/all, presence,
;; info events), desktop notifications with cached contact avatars and
;; click-to-focus, Romacs glass toasts, and customizable mode-line activity.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'romacs-jabber-look)
(require 'romacs-jabber-media)

(declare-function romacs-layer-notify "romacs-layer" (text &optional kind))
(declare-function notifications-notify "notifications" (&rest params))
(declare-function romacs-jabber-chat-find-buffer "romacs-jabber-chat" (account peer &optional thread-id))
(declare-function romacs-jabber-chat-open "romacs-jabber-chat" (account peer &optional type title &optional thread-id thread-title))

(defgroup romacs-jabber-alerts nil
  "Notifications, alert hooks, and mode-line activity for `romacs-jabber'."
  :group 'romacs-jabber)

(defcustom romacs-jabber-silent-mode nil
  "When non-nil, suppress all message, MUC, and presence alerts."
  :type 'boolean
  :group 'romacs-jabber-alerts)

(defcustom romacs-jabber-notify-desktop t
  "When non-nil, emit desktop notifications (category `jabber.message') on new messages."
  :type 'boolean
  :group 'romacs-jabber-alerts)

(defcustom romacs-jabber-notify-toast t
  "When non-nil, show Romacs glass toasts for incoming messages."
  :type 'boolean
  :group 'romacs-jabber-alerts)

(defcustom romacs-jabber-notifications-muc 'mentions
  "When to alert on MUC messages: `all', `mentions' only, or nil."
  :type '(choice (const :tag "All messages" all)
                 (const :tag "Mentions only" mentions)
                 (const :tag "Disabled" nil))
  :group 'romacs-jabber-alerts)

(defcustom romacs-jabber-mode-line-compact t
  "When non-nil, show compact `XMPP:N'; when nil, list shortened unread peers."
  :type 'boolean
  :group 'romacs-jabber-alerts)

(defcustom romacs-jabber-activity-muc-prefix "#"
  "Prefix for MUC rooms in detailed mode-line activity display."
  :type 'string
  :group 'romacs-jabber-alerts)

(defcustom romacs-jabber-alert-message-hooks '(romacs-jabber-alerts--default-notify)
  "Abnormal hook run as (MSG TITLE BODY) on incoming 1:1 messages."
  :type 'hook
  :group 'romacs-jabber-alerts)

(defcustom romacs-jabber-alert-muc-hooks '(romacs-jabber-alerts--default-muc-notify)
  "Abnormal hook run as (MSG TITLE BODY) on incoming MUC messages."
  :type 'hook
  :group 'romacs-jabber-alerts)

(defcustom romacs-jabber-alert-presence-hooks nil
  "Abnormal hook run as (PARAMS) on contact `presence.changed' events."
  :type 'hook
  :group 'romacs-jabber-alerts)

(defcustom romacs-jabber-alert-info-hooks nil
  "Abnormal hook run as (KIND TEXT) on informational events."
  :type 'hook
  :group 'romacs-jabber-alerts)

;;; Mode-line activity formatting

(defun romacs-jabber-alerts-shorten-peer (peer type)
  "Return a short mode-line display label for PEER of TYPE."
  (let* ((local (car (split-string (or peer "") "@")))
         (short (truncate-string-to-width local 10 nil nil "…")))
    (if (equal type "groupchat")
        (concat romacs-jabber-activity-muc-prefix short)
      short)))

(defun romacs-jabber-alerts-format-mode-line (total conversations accounts)
  "Pure formatter for `romacs-jabber-mode-line-string'."
  (cond
   ((and (> total 0) romacs-jabber-mode-line-compact)
    (concat " "
            (propertize (format "XMPP:%d" total)
                        'face 'romacs-jabber-header-unread
                        'help-echo "Unread XMPP messages")))
   ((> total 0)
    (let ((labels (mapconcat
                   (lambda (c)
                     (format "%s(%d)"
                             (romacs-jabber-alerts-shorten-peer (gethash "peer" c) (gethash "type" c))
                             (or (gethash "count" c) 0)))
                   conversations ",")))
      (concat " "
              (propertize (format "XMPP[%s]" labels)
                          'face 'romacs-jabber-header-unread
                          'help-echo "Unread XMPP conversations"))))
   ((cl-some (lambda (a) (equal (gethash "state" a) "connected")) accounts)
    (concat " " (propertize "XMPP" 'face 'romacs-jabber-muted)))
   (t "")))

;;; Default notification handlers

(defun romacs-jabber-alerts--send-notification (acc peer title body &optional buf)
  "Emit glass toast and/or desktop notification with contact avatar."
  (let ((summary (format "%s: %s" title body))
        (icon (or (romacs-jabber-media-avatar-path acc peer) "emacs")))
    (when (and romacs-jabber-notify-toast (fboundp 'romacs-layer-notify))
      (romacs-layer-notify summary))
    (when (and romacs-jabber-notify-desktop (not noninteractive))
      (cond
       ((and (featurep 'dbusbind)
             (require 'notifications nil t)
             (fboundp 'notifications-notify))
        (ignore-errors
          (notifications-notify
           :title title :body body
           :app-icon icon
           :category "jabber.message"
           :app-name "romacs-jabber"
           :actions (when (buffer-live-p buf) '("default" "Open chat"))
           :on-action (when (buffer-live-p buf)
                        (lambda (&rest _)
                          (when (buffer-live-p buf) (pop-to-buffer buf)))))))
       ((executable-find "notify-send")
        (ignore-errors
          (make-process :name "romacs-jabber-notify"
                        :command (list "notify-send" "-a" "romacs-jabber"
                                       "-c" "jabber.message" "-i" icon
                                       title body)
                        :connection-type 'pipe :noquery t
                        :buffer nil :sentinel #'ignore)))))))

(defun romacs-jabber-alerts--default-notify (msg title body)
  "Default 1:1 alert hook for MSG with TITLE and BODY."
  (let* ((acc (gethash "account" msg))
         (peer (gethash "peer" msg))
         (buf (romacs-jabber-chat-find-buffer acc peer (gethash "thread_id" msg))))
    (romacs-jabber-alerts--send-notification acc peer title body buf)))

(defun romacs-jabber-alerts--default-muc-notify (msg title body)
  "Default MUC alert hook respecting `romacs-jabber-notifications-muc'."
  (let* ((acc (gethash "account" msg))
         (peer (gethash "peer" msg))
         (own (car (split-string (or acc "") "@")))
         (raw (or (gethash "body" msg) ""))
         (mentioned (and (stringp own) (not (string-empty-p own))
                         (string-match-p (concat "\\_<" (regexp-quote own) "\\_>") raw)))
         (should (pcase romacs-jabber-notifications-muc
                   ('all t)
                   ('mentions mentioned)
                   (_ nil))))
    (when should
      (let ((buf (romacs-jabber-chat-find-buffer acc peer (gethash "thread_id" msg))))
        (romacs-jabber-alerts--send-notification acc peer title body buf)))))

(defun romacs-jabber-alerts-dispatch-message (msg)
  "Dispatch alert hooks for incoming MSG unless focused or in silent mode."
  (unless romacs-jabber-silent-mode
    (let* ((acc (gethash "account" msg))
           (peer (gethash "peer" msg))
           (dir (gethash "direction" msg))
           (type (gethash "type" msg))
           (buf (romacs-jabber-chat-find-buffer acc peer (gethash "thread_id" msg)))
           (visible-focused (and buf (eq (window-buffer (selected-window)) buf))))
      (when (and (equal dir "in") (not visible-focused))
        (let* ((sender (or (gethash "sender_nick" msg) peer))
               (title (if (equal type "groupchat") (format "%s (%s)" sender peer) sender))
               (body (truncate-string-to-width (or (gethash "body" msg) "") 120 nil nil "…")))
          (if (equal type "groupchat")
              (run-hook-with-args 'romacs-jabber-alert-muc-hooks msg title body)
            (run-hook-with-args 'romacs-jabber-alert-message-hooks msg title body)))))))

(defun romacs-jabber-alerts-dispatch-presence (params)
  "Run presence alert hooks unless in silent mode."
  (unless romacs-jabber-silent-mode
    (run-hook-with-args 'romacs-jabber-alert-presence-hooks params)))

(defun romacs-jabber-alerts-dispatch-info (kind text)
  "Run info alert hooks for KIND and TEXT unless in silent mode."
  (unless romacs-jabber-silent-mode
    (run-hook-with-args 'romacs-jabber-alert-info-hooks kind text)))

(provide 'romacs-jabber-alerts)
;;; romacs-jabber-alerts.el ends here
