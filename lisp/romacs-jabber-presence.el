;;; romacs-jabber-presence.el --- Autoaway, presence helpers & roster groups  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Author: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Idle-driven autoaway / extended-away presence transitions (with automatic
;; restore on activity), quick presence commands, and roster group helpers.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'romacs-jabber-rpc)

(defgroup romacs-jabber-autoaway nil
  "Change XMPP presence to away / xa after idleness."
  :group 'romacs-jabber)

(defcustom romacs-jabber-autoaway-timeout 5
  "Minutes of inactivity before setting presence to `away'.  0 disables."
  :type 'number
  :group 'romacs-jabber-autoaway)

(defcustom romacs-jabber-autoaway-xa-timeout 15
  "Minutes of inactivity before setting presence to `xa'.  0 disables."
  :type 'number
  :group 'romacs-jabber-autoaway)

(defcustom romacs-jabber-autoaway-status "Idle"
  "Status message used when autoaway sets presence to `away'."
  :type 'string
  :group 'romacs-jabber-autoaway)

(defcustom romacs-jabber-autoaway-xa-status "Extended away"
  "Status message used when autoaway sets presence to `xa'."
  :type 'string
  :group 'romacs-jabber-autoaway)

(defcustom romacs-jabber-autoaway-priority nil
  "Optional priority integer while autoaway (`away')."
  :type '(choice (const :tag "Unchanged" nil) integer)
  :group 'romacs-jabber-autoaway)

(defcustom romacs-jabber-autoaway-xa-priority nil
  "Optional priority integer while autoaway (`xa')."
  :type '(choice (const :tag "Unchanged" nil) integer)
  :group 'romacs-jabber-autoaway)

(defcustom romacs-jabber-default-show "online"
  "Default presence show restored when returning from autoaway."
  :type 'string
  :group 'romacs-jabber)

(defcustom romacs-jabber-default-status nil
  "Default presence status message restored when returning from autoaway."
  :type '(choice (const :tag "None" nil) string)
  :group 'romacs-jabber)

(defcustom romacs-jabber-default-priority 0
  "Default presence priority restored when returning from autoaway."
  :type 'integer
  :group 'romacs-jabber)

(defvar romacs-jabber-autoaway--timer nil "Periodic timer checking idle duration.")
(defvar romacs-jabber-autoaway--state nil "Current autoaway state: nil, `away', or `xa'.")

(defun romacs-jabber-presence--idle-seconds ()
  "Return current Emacs idle duration in seconds."
  (if-let* ((idle (current-idle-time)))
      (float-time idle)
    0.0))

(defun romacs-jabber-presence--desired-state (idle-secs)
  "Pure transition deciding autoaway state for IDLE-SECS."
  (let ((away-s (and (> romacs-jabber-autoaway-timeout 0) (* romacs-jabber-autoaway-timeout 60.0)))
        (xa-s (and (> romacs-jabber-autoaway-xa-timeout 0) (* romacs-jabber-autoaway-xa-timeout 60.0))))
    (cond
     ((and xa-s (>= idle-secs xa-s)) 'xa)
     ((and away-s (>= idle-secs away-s)) 'away)
     (t nil))))

(defun romacs-jabber-presence--send (show &optional status priority account)
  "Send `presence.set' RPC with SHOW, optional STATUS, PRIORITY, and ACCOUNT."
  (when (romacs-jabber-rpc-connected-p)
    (romacs-jabber-rpc-request
     "presence.set"
     (romacs-jabber-rpc-object
      "account" (or account :omit)
      "show" show
      "status" (if (and (stringp status) (not (string-empty-p status))) status :omit)
      "priority" (if (integerp priority) priority :omit)))))

(defun romacs-jabber-autoaway--tick ()
  "Check idle time and transition autoaway state when needed."
  (let ((desired (romacs-jabber-presence--desired-state (romacs-jabber-presence--idle-seconds))))
    (unless (eq desired romacs-jabber-autoaway--state)
      (setq romacs-jabber-autoaway--state desired)
      (pcase desired
        ('away (romacs-jabber-presence--send "away" romacs-jabber-autoaway-status romacs-jabber-autoaway-priority))
        ('xa (romacs-jabber-presence--send "xa" romacs-jabber-autoaway-xa-status romacs-jabber-autoaway-xa-priority))
        (_ (romacs-jabber-presence--send romacs-jabber-default-show romacs-jabber-default-status romacs-jabber-default-priority))))))

(defun romacs-jabber-autoaway--on-activity ()
  "Restore default presence immediately on user activity after autoaway."
  (when romacs-jabber-autoaway--state
    (setq romacs-jabber-autoaway--state nil)
    (romacs-jabber-presence--send romacs-jabber-default-show romacs-jabber-default-status romacs-jabber-default-priority)))

;;;###autoload
(defun romacs-jabber-autoaway-start ()
  "Start idle-driven autoaway / extended-away presence tracking."
  (interactive)
  (romacs-jabber-autoaway-stop)
  (setq romacs-jabber-autoaway--timer (run-at-time 30 30 #'romacs-jabber-autoaway--tick))
  (add-hook 'pre-command-hook #'romacs-jabber-autoaway--on-activity))

;;;###autoload
(defun romacs-jabber-autoaway-stop ()
  "Stop idle-driven autoaway tracking."
  (interactive)
  (when romacs-jabber-autoaway--timer
    (cancel-timer romacs-jabber-autoaway--timer)
    (setq romacs-jabber-autoaway--timer nil))
  (remove-hook 'pre-command-hook #'romacs-jabber-autoaway--on-activity)
  (setq romacs-jabber-autoaway--state nil))

;;;###autoload
(defun romacs-jabber-send-away-presence (&optional status)
  "Set presence to `away' with optional STATUS message."
  (interactive "sAway status (optional): ")
  (romacs-jabber-presence--send "away" status))

;;;###autoload
(defun romacs-jabber-send-xa-presence (&optional status)
  "Set presence to `xa' (extended away) with optional STATUS message."
  (interactive "sExtended away status (optional): ")
  (romacs-jabber-presence--send "xa" status))

;;;###autoload
(defun romacs-jabber-send-default-presence ()
  "Restore `romacs-jabber-default-show' / `romacs-jabber-default-status'."
  (interactive)
  (romacs-jabber-presence--send romacs-jabber-default-show romacs-jabber-default-status romacs-jabber-default-priority))

(provide 'romacs-jabber-presence)
;;; romacs-jabber-presence.el ends here
