;;; romacs-jabber-search.el --- FTS5 message search view  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Author: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Full-text message search buffer over the daemon's SQLite FTS5 index,
;; built on `romacs-list-mode'.  Press RET on any hit to open its chat.

;;; Code:

(require 'subr-x)
(require 'romacs-jabber-rpc)
(require 'romacs-jabber-look)
(require 'romacs-jabber-chat)

(require 'romacs-list nil t)

(declare-function romacs-list-render "romacs-list" (buffer rows &optional width))
(declare-function romacs-list-row "romacs-list" ())
(declare-function romacs-list-cells "romacs-list" (columns row width &optional head live))

(defvar-local romacs-jabber-search--query nil "Current search query string.")
(defvar-local romacs-jabber-search--hits nil "Latest list of search hit hash tables.")

(defvar-keymap romacs-jabber-search-mode-map
  :doc "Keymap for `romacs-jabber-search-mode'."
  :parent (if (boundp 'romacs-list-mode-map) romacs-list-mode-map special-mode-map)
  "RET" #'romacs-jabber-search-open
  "s" #'romacs-jabber-search)

(define-derived-mode romacs-jabber-search-mode romacs-list-mode "Jabber-Search"
  "Full-text message search results for `romacs-jabber'."
  (setq-local header-line-format
              '(:eval (format " Search: %s (%d hits)"
                              (or romacs-jabber-search--query "")
                              (length romacs-jabber-search--hits)))
              romacs-list-redraw-function #'romacs-jabber-search--redraw
              romacs-list-line-function #'romacs-jabber-search--format-row
              romacs-list-empty-function (lambda () (propertize "\n  No matching messages.\n" 'face 'romacs-jabber-muted))))

(defun romacs-jabber-search--format-row (row width)
  "Format search hit ROW at WIDTH columns."
  (let ((date (propertize (romacs-jabber-look-compact-date (plist-get row :timestamp)) 'face 'romacs-jabber-timestamp))
        (peer (propertize (plist-get row :peer) 'face 'bold))
        (snip (or (plist-get row :snippet) (plist-get row :body) "")))
    (if (fboundp 'romacs-list-cells)
        (romacs-list-cells
         (list (cons (lambda (_) (concat "  " date)) 10)
               (cons (lambda (_) peer) 28)
               (cons (lambda (_) snip) 'fill))
         row width)
      (format "  %-8s %-28s %s" date peer snip))))

(defun romacs-jabber-search--redraw (&optional _changed)
  "Render `romacs-jabber-search--hits' into the search buffer."
  (let ((rows (mapcar (lambda (h)
                        (list :id (gethash "id" h)
                              :kind 'hit
                              :account (gethash "account" h)
                              :peer (gethash "peer" h)
                              :type (gethash "type" h)
                              :is-muc-pm (or (eq (gethash "is_muc_pm" h) t)
                                             (and (equal (or (gethash "type" h) "chat") "chat")
                                                  (stringp (gethash "peer" h))
                                                  (string-match-p "/" (gethash "peer" h))))
                              :timestamp (gethash "timestamp" h)
                              :snippet (gethash "snippet" h)
                              :body (gethash "body" h)))
                      romacs-jabber-search--hits)))
    (if (fboundp 'romacs-list-render)
        (romacs-list-render (current-buffer) rows)
      (let ((inhibit-read-only t))
        (erase-buffer)
        (dolist (r rows)
          (insert (propertize (concat (romacs-jabber-search--format-row r (window-width)) "\n")
                              'romacs-list-row r)))))))

(defun romacs-jabber-search-open ()
  "Open the conversation containing the search hit at point."
  (interactive nil romacs-jabber-search-mode)
  (let* ((row (or (and (fboundp 'romacs-list-row) (romacs-list-row))
                  (get-text-property (pos-bol) 'romacs-list-row)
                  (user-error "No search hit at point")))
         (peer (plist-get row :peer))
         (type (or (plist-get row :type) "chat"))
         (is-pm (or (plist-get row :is-muc-pm)
                    (and (equal type "chat") (stringp peer) (string-match-p "/" peer)))))
    (romacs-jabber-chat-open (plist-get row :account) peer type nil nil nil is-pm)))

;;;###autoload
(defun romacs-jabber-search (query &optional account peer)
  "Search Jabber message history for QUERY, optionally scoped to ACCOUNT and PEER."
  (interactive "sSearch Jabber messages: ")
  (let ((buf (get-buffer-create "*jabber-search*")))
    (with-current-buffer buf
      (unless (derived-mode-p 'romacs-jabber-search-mode)
        (romacs-jabber-search-mode))
      (setq romacs-jabber-search--query query))
    (pop-to-buffer buf)
    (romacs-jabber-rpc-request
     "messages.search"
     (romacs-jabber-rpc-object
      "query" query
      "account" (or account :omit)
      "peer" (or peer :omit)
      "limit" 100)
     (lambda (res _err)
       (when (and res (buffer-live-p buf))
         (with-current-buffer buf
           (setq romacs-jabber-search--hits (gethash "hits" res))
           (romacs-jabber-search--redraw t)
           (force-mode-line-update)))))))

(provide 'romacs-jabber-search)
;;; romacs-jabber-search.el ends here
