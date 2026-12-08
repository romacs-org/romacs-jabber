;;; romacs-jabber-bookmarks.el --- Interactive MUC bookmarks manager  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Author: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Native `romacs-list-mode' manager for XEP-0402 Bookmarks 2 (with XEP-0048/0049
;; fallback handled transparently by the daemon): list, join, add, edit
;; name/nick/password, toggle autojoin, and remove bookmarks.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'keymap-popup)
(require 'romacs-jabber-rpc)
(require 'romacs-jabber-look)

(require 'romacs-list nil t)

(declare-function romacs-jabber--pick-account "romacs-jabber" (&optional account))
(declare-function romacs-jabber-join-muc "romacs-jabber" (room &optional nick account))
(declare-function romacs-list-render "romacs-list" (buffer rows &optional width))
(declare-function romacs-list-row "romacs-list" ())
(declare-function romacs-list-cells "romacs-list" (columns row width &optional head live))

(defcustom romacs-jabber-bookmarks-auto-add nil
  "When non-nil, automatically bookmark MUC rooms upon joining."
  :type 'boolean
  :group 'romacs-jabber)

(defvar-local romacs-jabber-bookmarks--account nil)
(defvar-local romacs-jabber-bookmarks--items nil)
(defvar-local romacs-jabber-bookmarks--backend nil)

(defvar-keymap romacs-jabber-bookmarks-mode-map
  :doc "Keymap for `romacs-jabber-bookmarks-mode'."
  :parent (if (boundp 'romacs-list-mode-map) romacs-list-mode-map special-mode-map)
  "RET" #'romacs-jabber-bookmarks-join
  "a" #'romacs-jabber-bookmarks-add
  "t" #'romacs-jabber-bookmarks-toggle-autojoin
  "r" #'romacs-jabber-bookmarks-set-name
  "N" #'romacs-jabber-bookmarks-set-nick
  "P" #'romacs-jabber-bookmarks-set-password
  "d" #'romacs-jabber-bookmarks-delete
  "g" #'romacs-jabber-bookmarks-refresh
  "C-c C-o" #'romacs-jabber-bookmarks-menu
  "?" #'romacs-jabber-bookmarks-menu)

(keymap-popup-annotate romacs-jabber-bookmarks-mode-map
  romacs-jabber-bookmarks-join "Join room"
  romacs-jabber-bookmarks-add "Add bookmark"
  romacs-jabber-bookmarks-toggle-autojoin "Toggle autojoin"
  romacs-jabber-bookmarks-set-name "Set name"
  romacs-jabber-bookmarks-set-nick "Set nick"
  romacs-jabber-bookmarks-set-password "Set password"
  romacs-jabber-bookmarks-delete "Delete bookmark"
  romacs-jabber-bookmarks-refresh "Refresh")

(defun romacs-jabber-bookmarks-menu ()
  "Show bookmarks actions popup."
  (interactive nil romacs-jabber-bookmarks-mode)
  (keymap-popup romacs-jabber-bookmarks-mode-map))

(define-derived-mode romacs-jabber-bookmarks-mode romacs-list-mode "Jabber-Bookmarks"
  "Interactive MUC bookmarks manager for `romacs-jabber'."
  (setq-local header-line-format
              '(:eval (format "  Bookmarks: %s (%s) · a add  t autojoin  r name  N nick  d delete"
                              (or romacs-jabber-bookmarks--account "")
                              (or romacs-jabber-bookmarks--backend "pep")))
              romacs-list-redraw-function #'romacs-jabber-bookmarks--redraw
              romacs-list-line-function #'romacs-jabber-bookmarks--format-row
              romacs-list-empty-function (lambda () (propertize "\n  No bookmarks saved. Press `a' to add one.\n" 'face 'romacs-jabber-muted))))

(defun romacs-jabber-bookmarks--format-row (row width)
  "Format bookmark ROW at WIDTH."
  (let* ((auto (if (plist-get row :autojoin)
                   (propertize "[auto]" 'face 'romacs-jabber-presence-online)
                 (propertize "      " 'face 'romacs-jabber-muted)))
         (name (propertize (or (plist-get row :name) (plist-get row :jid)) 'face 'bold))
         (jid (propertize (plist-get row :jid) 'face 'romacs-jabber-muted))
         (nick (if-let* ((n (plist-get row :nick))) (format "as %s" n) ""))
         (pw (if (plist-get row :password) (propertize " [pw]" 'face 'romacs-jabber-presence-away) "")))
    (if (fboundp 'romacs-list-cells)
        (romacs-list-cells
         (list (cons (lambda (_) (concat "  " auto)) 9)
               (cons (lambda (_) name) 24)
               (cons (lambda (_) jid) 34)
               (cons (lambda (_) (concat nick pw)) 'fill))
         row width)
      (format "  %s %-22s %-32s %s%s" auto name jid nick pw))))

(defun romacs-jabber-bookmarks--redraw (&optional _changed)
  "Render `romacs-jabber-bookmarks--items' into the buffer."
  (let ((rows (mapcar (lambda (bm)
                        (list :id (gethash "jid" bm)
                              :jid (gethash "jid" bm)
                              :name (gethash "name" bm)
                              :nick (gethash "nick" bm)
                              :autojoin (eq (gethash "autojoin" bm) t)
                              :password (gethash "password" bm)))
                      romacs-jabber-bookmarks--items)))
    (if (fboundp 'romacs-list-render)
        (romacs-list-render (current-buffer) rows)
      (let ((inhibit-read-only t))
        (erase-buffer)
        (dolist (r rows)
          (insert (propertize (concat (romacs-jabber-bookmarks--format-row r (window-width)) "\n")
                              'romacs-list-row r)))))))

(defun romacs-jabber-bookmarks--row ()
  "Return bookmark plist at point."
  (or (and (fboundp 'romacs-list-row) (romacs-list-row))
      (get-text-property (pos-bol) 'romacs-list-row)
      (user-error "No bookmark at point")))

(defun romacs-jabber-bookmarks--save (acc row)
  "Persist updated bookmark ROW on ACC and refresh."
  (let ((buf (current-buffer)))
    (romacs-jabber-rpc-request
     "bookmarks.set"
     (romacs-jabber-rpc-object
      "account" acc
      "jid" (plist-get row :jid)
      "name" (or (plist-get row :name) :omit)
      "nick" (or (plist-get row :nick) :omit)
      "autojoin" (if (plist-get row :autojoin) t :false)
      "password" (or (plist-get row :password) :omit))
     (lambda (_res err)
       (if err
           (message "Bookmark save failed: %s" (romacs-jabber-rpc-error-message err))
         (when (buffer-live-p buf)
           (with-current-buffer buf (romacs-jabber-bookmarks-refresh))))))))

(defun romacs-jabber-bookmarks-join ()
  "Join the bookmarked room at point."
  (interactive nil romacs-jabber-bookmarks-mode)
  (let ((row (romacs-jabber-bookmarks--row)))
    (romacs-jabber-join-muc (plist-get row :jid) (plist-get row :nick) romacs-jabber-bookmarks--account)))

(defun romacs-jabber-bookmarks-add (room name nick autojoin)
  "Add a new MUC bookmark for ROOM."
  (interactive
   (list (read-string "Room JID: ")
         (read-string "Display name (optional): ")
         (read-string "Nickname (optional): ")
         (y-or-n-p "Autojoin on connect? ")))
  (romacs-jabber-bookmarks--save
   romacs-jabber-bookmarks--account
   (list :jid room
         :name (unless (string-empty-p name) name)
         :nick (unless (string-empty-p nick) nick)
         :autojoin autojoin)))

(defun romacs-jabber-bookmarks-toggle-autojoin ()
  "Toggle autojoin on the bookmark at point."
  (interactive nil romacs-jabber-bookmarks-mode)
  (let ((row (copy-sequence (romacs-jabber-bookmarks--row))))
    (plist-put row :autojoin (not (plist-get row :autojoin)))
    (romacs-jabber-bookmarks--save romacs-jabber-bookmarks--account row)))

(defun romacs-jabber-bookmarks-set-name ()
  "Edit display name of the bookmark at point."
  (interactive nil romacs-jabber-bookmarks-mode)
  (let* ((row (copy-sequence (romacs-jabber-bookmarks--row)))
         (name (read-string "Bookmark name: " (or (plist-get row :name) ""))))
    (plist-put row :name (unless (string-empty-p name) name))
    (romacs-jabber-bookmarks--save romacs-jabber-bookmarks--account row)))

(defun romacs-jabber-bookmarks-set-nick ()
  "Edit nickname of the bookmark at point."
  (interactive nil romacs-jabber-bookmarks-mode)
  (let* ((row (copy-sequence (romacs-jabber-bookmarks--row)))
         (nick (read-string "Bookmark nick: " (or (plist-get row :nick) ""))))
    (plist-put row :nick (unless (string-empty-p nick) nick))
    (romacs-jabber-bookmarks--save romacs-jabber-bookmarks--account row)))

(defun romacs-jabber-bookmarks-set-password ()
  "Edit password of the bookmark at point."
  (interactive nil romacs-jabber-bookmarks-mode)
  (let* ((row (copy-sequence (romacs-jabber-bookmarks--row)))
         (pw (read-passwd "Room password (blank to clear): ")))
    (plist-put row :password (unless (string-empty-p pw) pw))
    (romacs-jabber-bookmarks--save romacs-jabber-bookmarks--account row)))

(defun romacs-jabber-bookmarks-delete ()
  "Delete the bookmark at point."
  (interactive nil romacs-jabber-bookmarks-mode)
  (let* ((row (romacs-jabber-bookmarks--row))
         (jid (plist-get row :jid))
         (buf (current-buffer)))
    (when (yes-or-no-p (format "Remove bookmark %s? " jid))
      (romacs-jabber-rpc-request
       "bookmarks.remove" (romacs-jabber-rpc-object "account" romacs-jabber-bookmarks--account "jid" jid)
       (lambda (_r err)
         (if err
             (message "Remove bookmark failed: %s" (romacs-jabber-rpc-error-message err))
           (when (buffer-live-p buf)
             (with-current-buffer buf (romacs-jabber-bookmarks-refresh)))))))))

(defun romacs-jabber-bookmarks-refresh ()
  "Reload bookmarks from the daemon."
  (interactive nil romacs-jabber-bookmarks-mode)
  (let ((buf (current-buffer))
        (acc romacs-jabber-bookmarks--account))
    (romacs-jabber-rpc-request
     "bookmarks.list" (romacs-jabber-rpc-object "account" acc)
     (lambda (res err)
       (cond
        (err (message "Bookmarks failed: %s" (romacs-jabber-rpc-error-message err)))
        ((buffer-live-p buf)
         (with-current-buffer buf
           (setq romacs-jabber-bookmarks--items (gethash "bookmarks" res)
                 romacs-jabber-bookmarks--backend (gethash "backend" res))
           (romacs-jabber-bookmarks--redraw t)
           (force-mode-line-update))))))))

;;;###autoload
(defun romacs-jabber-bookmarks (&optional account)
  "Open the interactive MUC bookmarks manager for ACCOUNT."
  (interactive)
  (let* ((acc (romacs-jabber--pick-account account))
         (buf (get-buffer-create (format "*jabber-bookmarks:%s*" acc))))
    (with-current-buffer buf
      (unless (derived-mode-p 'romacs-jabber-bookmarks-mode)
        (romacs-jabber-bookmarks-mode))
      (setq romacs-jabber-bookmarks--account acc))
    (pop-to-buffer buf)
    (with-current-buffer buf (romacs-jabber-bookmarks-refresh))
    buf))

(provide 'romacs-jabber-bookmarks)
;;; romacs-jabber-bookmarks.el ends here
