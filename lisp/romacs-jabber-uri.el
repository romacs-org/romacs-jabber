;;; romacs-jabber-uri.el --- RFC 5122 XMPP URI parsing and dispatch  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Author: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Pure parsing and command dispatch for `xmpp:' URIs (`?join', `?register',
;; `?command;node=...', `?message;body=...', and default 1:1 chat).

;;; Code:

(require 'url-parse)
(require 'url-util)
(require 'subr-x)

(declare-function romacs-jabber--pick-account "romacs-jabber" (&optional account))
(declare-function romacs-jabber-chat-open "romacs-jabber-chat" (account peer &optional type title &optional thread-id thread-title))
(declare-function romacs-jabber-join-muc "romacs-jabber" (room &optional nick account))
(declare-function romacs-jabber-register "romacs-jabber-info" (jid &optional account))
(declare-function romacs-jabber-ahc-execute "romacs-jabber-info" (jid node &optional account))
(declare-function romacs-jabber-composer-open "romacs-jabber-composer" (chat &optional context initial-text window))

(defun romacs-jabber-uri--parse-args (text)
  "Parse semicolon-delimited URI query arguments TEXT into an alist."
  (when (and (stringp text) (not (string-empty-p text)))
    (mapcar (lambda (pair)
              (let ((parts (split-string pair "=")))
                (cons (car parts)
                      (and (cadr parts) (url-unhex-string (cadr parts))))))
            (split-string text ";"))))

(defun romacs-jabber-uri-parse (uri)
  "Parse RFC 5122 XMPP URI into plist (:jid JID :method METHOD :args ALIST)."
  (when (string-match-p "//" uri)
    (user-error "XMPP URIs with authority component are not supported"))
  (unless (string-match "\\`xmpp:\\([^?]+\\)\\(?:\\?\\([a-z]+\\)\\(?:;\\(.*\\)\\)?\\)?\\'" uri)
    (user-error "Invalid XMPP URI: %s" uri))
  (list :jid (url-unhex-string (match-string 1 uri))
        :method (match-string 2 uri)
        :args (romacs-jabber-uri--parse-args (match-string 3 uri))))

;;;###autoload
(defun romacs-jabber-handle-uri (uri &optional account)
  "Parse and dispatch XMPP URI on ACCOUNT."
  (interactive "sXMPP URI: ")
  (let* ((data (romacs-jabber-uri-parse uri))
         (acc (romacs-jabber--pick-account account))
         (jid (plist-get data :jid))
         (method (plist-get data :method))
         (args (plist-get data :args)))
    (pcase method
      ("join"
       (romacs-jabber-join-muc jid nil acc))
      ("register"
       (romacs-jabber-register jid acc))
      ("command"
       (romacs-jabber-ahc-execute jid (cdr (assoc "node" args)) acc))
      ("message"
       (let ((buf (romacs-jabber-chat-open acc jid "chat")))
         (when-let* ((body (cdr (assoc "body" args))))
           (romacs-jabber-composer-open buf '(:mode send :append t) body))))
      (_
       (romacs-jabber-chat-open acc jid "chat")))))

(defun romacs-jabber-url-xmpp (url)
  "Integration hook for `url-xmpp' dispatching parsed URL."
  (romacs-jabber-handle-uri (url-recreate-url url)))

(fset 'url-xmpp #'romacs-jabber-url-xmpp)

(provide 'romacs-jabber-uri)
;;; romacs-jabber-uri.el ends here
