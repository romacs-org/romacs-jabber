;;; romacs-jabber-threads.el --- XEP-0201 Message Threads browser & sessions  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Author: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Native `romacs-list-mode' browser and dedicated thread buffer commands for
;; XEP-0201 Message Threads with parent-child hierarchy and local titles.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'keymap-popup)
(require 'romacs-jabber-rpc)
(require 'romacs-jabber-look)
(require 'romacs-jabber-chat-format)

(require 'romacs-list nil t)

(declare-function romacs-jabber-chat-open "romacs-jabber-chat" (account peer &optional type title thread-id thread-title is-muc-pm))
(declare-function romacs-list-render "romacs-list" (buffer rows &optional width))
(declare-function romacs-list-row "romacs-list" ())
(declare-function romacs-list-cells "romacs-list" (columns row width &optional head live))

(defvar-local romacs-jabber-threads--account nil)
(defvar-local romacs-jabber-threads--peer nil)
(defvar-local romacs-jabber-threads--type "chat")
(defvar-local romacs-jabber-threads--title nil)
(defvar-local romacs-jabber-threads--is-muc-pm nil)
(defvar-local romacs-jabber-threads--items nil)

(defvar-keymap romacs-jabber-threads-mode-map
  :doc "Keymap for `romacs-jabber-threads-mode'."
  :parent (if (boundp 'romacs-list-mode-map) romacs-list-mode-map special-mode-map)
  "RET" #'romacs-jabber-threads-open
  "n" #'romacs-jabber-threads-new
  "s" #'romacs-jabber-threads-new-child
  "r" #'romacs-jabber-threads-rename
  "g" #'romacs-jabber-threads-refresh
  "C-c C-o" #'romacs-jabber-threads-menu
  "?" #'romacs-jabber-threads-menu)

(keymap-popup-annotate romacs-jabber-threads-mode-map
  romacs-jabber-threads-open "Open thread"
  romacs-jabber-threads-new "New thread"
  romacs-jabber-threads-new-child "New child thread"
  romacs-jabber-threads-rename "Set thread title"
  romacs-jabber-threads-refresh "Refresh")

(defun romacs-jabber-threads-menu ()
  "Show thread browser popup menu."
  (interactive nil romacs-jabber-threads-mode)
  (keymap-popup romacs-jabber-threads-mode-map))

(define-derived-mode romacs-jabber-threads-mode romacs-list-mode "Jabber-Threads"
  "Interactive XEP-0201 message thread browser."
  (setq-local header-line-format
              '(:eval (format "  Threads in %s (%d) · RET open  n new  s child  r title"
                              (or romacs-jabber-threads--title romacs-jabber-threads--peer "")
                              (length romacs-jabber-threads--items)))
              romacs-list-redraw-function #'romacs-jabber-threads--redraw
              romacs-list-line-function #'romacs-jabber-threads--format-row
              romacs-list-empty-function (lambda () (propertize "\n  No threads yet. Press `n' to start one.\n" 'face 'romacs-jabber-muted))))

(defun romacs-jabber-threads--format-row (row width)
  "Format thread ROW at WIDTH."
  (let* ((indent (if (plist-get row :parent-id) "    ↳ " "  "))
         (label (propertize (or (plist-get row :title)
                                (plist-get row :root-preview)
                                (plist-get row :thread-id))
                            'face 'bold))
         (cnt (propertize (format "%d msgs" (or (plist-get row :count) 0)) 'face 'romacs-jabber-muted))
         (date (propertize (romacs-jabber-look-compact-date (plist-get row :updated)) 'face 'romacs-jabber-timestamp)))
    (if (fboundp 'romacs-list-cells)
        (romacs-list-cells
         (list (cons (lambda (_) (concat indent label)) 'fill)
               (cons (lambda (_) cnt) 10)
               (cons (lambda (_) date) 10))
         row width)
      (format "%s%-46s %-10s %s" indent label cnt date))))

(defun romacs-jabber-threads--redraw (&optional _changed)
  "Render `romacs-jabber-threads--items' into the buffer."
  (let ((rows (mapcar (lambda (th)
                        (list :id (gethash "thread_id" th)
                              :thread-id (gethash "thread_id" th)
                              :parent-id (gethash "parent_id" th)
                              :title (gethash "title" th)
                              :root-preview (gethash "root_preview" th)
                              :count (gethash "message_count" th)
                              :updated (gethash "updated_at" th)))
                      romacs-jabber-threads--items)))
    (if (fboundp 'romacs-list-render)
        (romacs-list-render (current-buffer) rows)
      (let ((inhibit-read-only t))
        (erase-buffer)
        (dolist (r rows)
          (insert (propertize (concat (romacs-jabber-threads--format-row r (window-width)) "\n")
                              'romacs-list-row r)))))))

(defun romacs-jabber-threads--row ()
  "Return thread plist at point."
  (or (and (fboundp 'romacs-list-row) (romacs-list-row))
      (get-text-property (pos-bol) 'romacs-list-row)
      (user-error "No thread at point")))

(defun romacs-jabber-threads-open ()
  "Open a dedicated chat buffer for the thread at point."
  (interactive nil romacs-jabber-threads-mode)
  (let* ((row (romacs-jabber-threads--row))
         (tid (plist-get row :thread-id))
         (ttitle (or (plist-get row :title) (plist-get row :root-preview) tid))
         (is-pm (or romacs-jabber-threads--is-muc-pm
                    (and (equal romacs-jabber-threads--type "chat")
                         (stringp romacs-jabber-threads--peer)
                         (string-match-p "/" romacs-jabber-threads--peer)))))
    (romacs-jabber-chat-open romacs-jabber-threads--account
                             romacs-jabber-threads--peer
                             romacs-jabber-threads--type
                             romacs-jabber-threads--title
                             tid ttitle is-pm)))

(defun romacs-jabber-threads--create (acc peer type conv-title &optional parent-id is-muc-pm)
  "Create a new XEP-0201 thread (optionally under PARENT-ID) and open it."
  (let ((title (read-string "Thread title (optional): "))
        (pm-p (or is-muc-pm
                  (and (equal type "chat") (stringp peer) (string-match-p "/" peer)))))
    (romacs-jabber-rpc-request
     "threads.create"
     (romacs-jabber-rpc-object
      "account" acc "peer" peer
      "parent_id" (or parent-id :omit)
      "title" (if (string-empty-p title) :omit title))
     (lambda (res err)
       (if err
           (message "Create thread failed: %s" (romacs-jabber-rpc-error-message err))
         (let* ((th (gethash "thread" res))
                (tid (gethash "thread_id" th))
                (ttitle (or (gethash "title" th) tid)))
           (romacs-jabber-chat-open acc peer type conv-title tid ttitle pm-p)))))))

(defun romacs-jabber-threads-new ()
  "Create and open a new top-level thread."
  (interactive nil romacs-jabber-threads-mode)
  (romacs-jabber-threads--create romacs-jabber-threads--account
                                 romacs-jabber-threads--peer
                                 romacs-jabber-threads--type
                                 romacs-jabber-threads--title
                                 nil
                                 romacs-jabber-threads--is-muc-pm))

(defun romacs-jabber-threads-new-child ()
  "Create and open a child thread under the thread at point."
  (interactive nil romacs-jabber-threads-mode)
  (let ((parent (plist-get (romacs-jabber-threads--row) :thread-id)))
    (romacs-jabber-threads--create romacs-jabber-threads--account
                                   romacs-jabber-threads--peer
                                   romacs-jabber-threads--type
                                   romacs-jabber-threads--title
                                   parent
                                   romacs-jabber-threads--is-muc-pm)))

(defun romacs-jabber-threads-rename ()
  "Set a local display title for the thread at point."
  (interactive nil romacs-jabber-threads-mode)
  (let* ((row (romacs-jabber-threads--row))
         (tid (plist-get row :thread-id))
         (title (read-string "Thread title: " (or (plist-get row :title) "")))
         (buf (current-buffer)))
    (romacs-jabber-rpc-request
     "threads.set_title"
     (romacs-jabber-rpc-object "account" romacs-jabber-threads--account
                               "peer" romacs-jabber-threads--peer
                               "thread_id" tid "title" title)
     (lambda (_res err)
       (if err
           (message "Rename thread failed: %s" (romacs-jabber-rpc-error-message err))
         (when (buffer-live-p buf)
           (with-current-buffer buf (romacs-jabber-threads-refresh))))))))

(defvar-local romacs-jabber-threads--generation 0
  "Monotonic request counter discarding stale `threads.list' replies.")

(defun romacs-jabber-threads-refresh ()
  "Reload threads for the current conversation."
  (interactive nil romacs-jabber-threads-mode)
  (let ((buf (current-buffer))
        (gen (cl-incf romacs-jabber-threads--generation)))
    (romacs-jabber-rpc-request
     "threads.list"
     (romacs-jabber-rpc-object "account" romacs-jabber-threads--account "peer" romacs-jabber-threads--peer)
     (lambda (res _err)
       (when (and res (buffer-live-p buf)
                  (= gen (buffer-local-value 'romacs-jabber-threads--generation buf)))
         (with-current-buffer buf
           (setq romacs-jabber-threads--items (gethash "threads" res))
           (romacs-jabber-threads--redraw t)
           (force-mode-line-update)))))))

;;;###autoload
(defun romacs-jabber-thread-browse ()
  "Browse XEP-0201 message threads in the current chat buffer."
  (interactive nil romacs-jabber-chat-mode)
  (let ((acc romacs-jabber-chat--account)
        (peer romacs-jabber-chat--peer)
        (type romacs-jabber-chat--type)
        (title romacs-jabber-chat--title)
        (is-pm (or (and (boundp 'romacs-jabber-chat--is-muc-pm) romacs-jabber-chat--is-muc-pm)
                   (and (equal romacs-jabber-chat--type "chat")
                        (stringp romacs-jabber-chat--peer)
                        (string-match-p "/" romacs-jabber-chat--peer))))
        (buf (get-buffer-create (format "*jabber-threads:%s:%s*"
                                        romacs-jabber-chat--account
                                        romacs-jabber-chat--peer))))
    (with-current-buffer buf
      (unless (derived-mode-p 'romacs-jabber-threads-mode)
        (romacs-jabber-threads-mode))
      (setq romacs-jabber-threads--account acc
            romacs-jabber-threads--peer peer
            romacs-jabber-threads--type type
            romacs-jabber-threads--title title
            romacs-jabber-threads--is-muc-pm (and is-pm t)))
    (pop-to-buffer buf)
    (with-current-buffer buf (romacs-jabber-threads-refresh))
    buf))

;;;###autoload
(defun romacs-jabber-thread-start ()
  "Start a new XEP-0201 message thread in the current conversation."
  (interactive nil romacs-jabber-chat-mode)
  (romacs-jabber-threads--create romacs-jabber-chat--account
                                 romacs-jabber-chat--peer
                                 romacs-jabber-chat--type
                                 romacs-jabber-chat--title
                                 romacs-jabber-chat--thread-id
                                 (and (boundp 'romacs-jabber-chat--is-muc-pm)
                                      romacs-jabber-chat--is-muc-pm)))

(provide 'romacs-jabber-threads)
;;; romacs-jabber-threads.el ends here
