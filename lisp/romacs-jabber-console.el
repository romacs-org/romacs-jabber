;;; romacs-jabber-console.el --- Live XMPP XML stanza console  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Author: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Optional live XMPP XML stream inspector (`M-x romacs-jabber-console').
;; Subscribes to `xml.stanza' events only while open and unsubscribes on kill.

;;; Code:

(require 'romacs-jabber-rpc)
(require 'romacs-jabber-look)

(defconst romacs-jabber-console-buffer-name "*jabber-xml-console*"
  "Buffer name for the live XML stanza console.")

(define-derived-mode romacs-jabber-console-mode special-mode "Jabber-XML"
  "Read-only live XMPP XML stanza inspector."
  (setq-local truncate-lines nil word-wrap t)
  (add-hook 'kill-buffer-hook #'romacs-jabber-console--on-kill nil t))

(defun romacs-jabber-console--on-kill ()
  "Unsubscribe from daemon XML streaming when console closes."
  (when (romacs-jabber-rpc-connected-p)
    (romacs-jabber-rpc-request "debug.subscribe_xml"
                               (romacs-jabber-rpc-object "enabled" :false))))

(defun romacs-jabber-console--append (entry)
  "Append one XML log ENTRY hash table to the console buffer if live."
  (when-let* ((buf (get-buffer romacs-jabber-console-buffer-name))
              ((buffer-live-p buf)))
    (with-current-buffer buf
      (let* ((inhibit-read-only t)
             (dir (gethash "direction" entry))
             (acc (gethash "account" entry))
             (xml (gethash "xml" entry))
             (tag (if (equal dir "out")
                      (propertize ">>>" 'face 'romacs-jabber-presence-online)
                    (propertize "<<<" 'face 'romacs-jabber-presence-away))))
        (save-excursion
          (goto-char (point-max))
          (insert (format "%s %s\n%s\n\n"
                          tag
                          (propertize (or acc "") 'face 'romacs-jabber-muted)
                          (or xml ""))))))))

;;;###autoload
(defun romacs-jabber-console ()
  "Open the live XMPP XML stanza console."
  (interactive)
  (let ((buf (get-buffer-create romacs-jabber-console-buffer-name)))
    (with-current-buffer buf
      (unless (derived-mode-p 'romacs-jabber-console-mode)
        (romacs-jabber-console-mode))
      (let ((inhibit-read-only t)) (erase-buffer)))
    (pop-to-buffer buf)
    (romacs-jabber-rpc-request
     "debug.xml_tail" (romacs-jabber-rpc-object "limit" 50)
     (lambda (res _err)
       (when res
         (dolist (e (gethash "entries" res))
           (romacs-jabber-console--append e)))))
    (romacs-jabber-rpc-request
     "debug.subscribe_xml" (romacs-jabber-rpc-object "enabled" t))))

(provide 'romacs-jabber-console)
;;; romacs-jabber-console.el ends here
