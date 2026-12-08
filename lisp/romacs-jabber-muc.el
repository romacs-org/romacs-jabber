;;; romacs-jabber-muc.el --- Full MUC room commands & participants UI  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Author: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Complete XEP-0045 / XEP-0249 / XEP-0425 Multi-User Chat commands for
;; `romacs-jabber': participants list with private PM launch, room creation &
;; XEP-0004 configuration form, nick change, role/affiliation management &
;; affiliation lists, kick/ban, direct & mediated invites, and retract-by-occupant.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'keymap-popup)
(require 'romacs-jabber-rpc)
(require 'romacs-jabber-look)
(require 'romacs-jabber-xdata)
(require 'romacs-jabber-chat-format)

(require 'romacs-list nil t)

(declare-function romacs-jabber-chat-open "romacs-jabber-chat" (account peer &optional type title thread-id thread-title is-muc-pm))
(declare-function romacs-jabber-chat--require-muc "romacs-jabber-chat" ())
(declare-function romacs-jabber-chat--rpc-callback "romacs-jabber-chat" (action &optional on-error))
(declare-function romacs-jabber-chat-participants "romacs-jabber-chat" (buffer))
(declare-function romacs-jabber-join-muc "romacs-jabber" (room &optional nick account))
(declare-function romacs-list-render "romacs-list" (buffer rows &optional width))
(declare-function romacs-list-row "romacs-list" ())
(declare-function romacs-list-cells "romacs-list" (columns row width &optional head live))

(defvar-keymap romacs-jabber-muc-actions-map
  :doc "MUC room actions keymap."
  "p" #'romacs-jabber-muc-show-participants
  "P" #'romacs-jabber-muc-private
  "n" #'romacs-jabber-muc-nick
  "t" #'romacs-jabber-muc-set-subject
  "c" #'romacs-jabber-muc-configure
  "i" #'romacs-jabber-muc-invite
  "b" #'romacs-jabber-muc-toggle-bookmark
  "r" #'romacs-jabber-muc-set-role
  "a" #'romacs-jabber-muc-set-affiliation
  "A" #'romacs-jabber-muc-affiliations-list
  "k" #'romacs-jabber-muc-kick
  "B" #'romacs-jabber-muc-ban
  "R" #'romacs-jabber-muc-retract-by-occupant
  "l" #'romacs-jabber-muc-leave)

(keymap-popup-annotate romacs-jabber-muc-actions-map
  romacs-jabber-muc-show-participants "Participants"
  romacs-jabber-muc-private "Private PM"
  romacs-jabber-muc-nick "Change nick"
  romacs-jabber-muc-set-subject "Set topic"
  romacs-jabber-muc-configure "Configure room"
  romacs-jabber-muc-invite "Invite user"
  romacs-jabber-muc-toggle-bookmark "Bookmark room"
  romacs-jabber-muc-set-role "Set role"
  romacs-jabber-muc-set-affiliation "Set affiliation"
  romacs-jabber-muc-affiliations-list "Affiliation list"
  romacs-jabber-muc-kick "Kick nick"
  romacs-jabber-muc-ban "Ban JID"
  romacs-jabber-muc-retract-by-occupant "Retract by occupant"
  romacs-jabber-muc-leave "Leave room")

;;; Participants viewer

(defvar-local romacs-jabber-muc--part-account nil)
(defvar-local romacs-jabber-muc--part-room nil)

(defvar-keymap romacs-jabber-muc-participants-mode-map
  :doc "Keymap for MUC participants list."
  :parent (if (boundp 'romacs-list-mode-map) romacs-list-mode-map special-mode-map)
  "RET" #'romacs-jabber-muc-participants-pm)

(define-derived-mode romacs-jabber-muc-participants-mode romacs-list-mode "Jabber-Participants"
  "Interactive participant list for a MUC room (RET starts private PM)."
  (setq-local romacs-list-line-function #'romacs-jabber-muc--format-participant
              romacs-list-empty-function (lambda () (propertize "\n  No participants visible.\n" 'face 'romacs-jabber-muted))))

(defun romacs-jabber-muc--format-participant (row width)
  "Format MUC participant ROW at WIDTH."
  (let ((dot (romacs-jabber-look-presence-dot (or (plist-get row :show) "online")))
        (nick (propertize (plist-get row :nick) 'face (romacs-jabber-look-author-face (plist-get row :nick) nil)))
        (role (propertize (format "%s/%s" (or (plist-get row :affiliation) "none") (or (plist-get row :role) "participant"))
                          'face 'romacs-jabber-muted))
        (jid (propertize (or (plist-get row :jid) "") 'face 'romacs-jabber-muted)))
    (if (fboundp 'romacs-list-cells)
        (romacs-list-cells (list (cons (lambda (_) (concat "  " dot " " nick)) 24)
                                 (cons (lambda (_) role) 22)
                                 (cons (lambda (_) jid) 'fill))
                           row width)
      (format "  %s %-20s %-20s %s" dot nick role jid))))

(defun romacs-jabber-muc-participants-pm ()
  "Open a private 1:1 chat with the MUC participant at point."
  (interactive nil romacs-jabber-muc-participants-mode)
  (let* ((row (or (and (fboundp 'romacs-list-row) (romacs-list-row))
                  (get-text-property (pos-bol) 'romacs-list-row)
                  (user-error "No participant at point")))
         (nick (plist-get row :nick))
         (full (format "%s/%s" romacs-jabber-muc--part-room nick)))
    (romacs-jabber-chat-open romacs-jabber-muc--part-account full "chat" (format "%s (PM)" nick) nil nil t)))

(defun romacs-jabber-muc-show-participants ()
  "Display participants in the current MUC room."
  (interactive nil romacs-jabber-chat-mode)
  (romacs-jabber-chat--require-muc)
  (let* ((acc romacs-jabber-chat--account)
         (room romacs-jabber-chat--peer)
         (parts romacs-jabber-chat--participants)
         (buf (get-buffer-create (format "*jabber-participants:%s*" room)))
         (rows (mapcar (lambda (p)
                         (list :id (gethash "nick" p)
                               :nick (gethash "nick" p)
                               :jid (gethash "jid" p)
                               :show (gethash "show" p)
                               :role (gethash "role" p)
                               :affiliation (gethash "affiliation" p)))
                       parts)))
    (with-current-buffer buf
      (unless (derived-mode-p 'romacs-jabber-muc-participants-mode)
        (romacs-jabber-muc-participants-mode))
      (setq romacs-jabber-muc--part-account acc
            romacs-jabber-muc--part-room room
            header-line-format (format "  Participants in %s (%d) · RET private message" room (length rows)))
      (if (fboundp 'romacs-list-render)
          (romacs-list-render buf rows)
        (let ((inhibit-read-only t))
          (erase-buffer)
          (dolist (r rows)
            (insert (propertize (concat (romacs-jabber-muc--format-participant r (window-width)) "\n")
                                'romacs-list-row r))))))
    (pop-to-buffer buf)))

;;; Room actions

(defun romacs-jabber-muc-private (nick)
  "Open a MUC private message chat with occupant NICK in the current room."
  (interactive
   (progn
     (romacs-jabber-chat--require-muc)
     (list (completing-read "Private message nick: " (romacs-jabber-chat-participants (current-buffer)) nil nil))))
  (romacs-jabber-chat--require-muc)
  (let ((full (format "%s/%s" romacs-jabber-chat--peer nick)))
    (romacs-jabber-chat-open romacs-jabber-chat--account full "chat" (format "%s (PM)" nick) nil nil t)))

(defun romacs-jabber-muc-nick (new-nick)
  "Change your nickname in the current MUC room to NEW-NICK."
  (interactive "sNew nickname: ")
  (romacs-jabber-chat--require-muc)
  (romacs-jabber-rpc-request
   "muc.nick"
   (romacs-jabber-rpc-object "account" romacs-jabber-chat--account "room" romacs-jabber-chat--peer "nick" new-nick)
   (romacs-jabber-chat--rpc-callback (format "Change nick to %s" new-nick))))

(defun romacs-jabber-muc-set-subject ()
  "Set the topic/subject of the current MUC room."
  (interactive nil romacs-jabber-chat-mode)
  (romacs-jabber-chat--require-muc)
  (let ((subj (read-string "Room topic: " (or romacs-jabber-chat--subject ""))))
    (romacs-jabber-rpc-request
     "muc.subject"
     (romacs-jabber-rpc-object "account" romacs-jabber-chat--account "room" romacs-jabber-chat--peer "subject" subj)
     (romacs-jabber-chat--rpc-callback "Set topic"))))

(defun romacs-jabber-muc-configure ()
  "Fetch and edit the XEP-0004 configuration form for the current MUC room."
  (interactive nil romacs-jabber-chat-mode)
  (romacs-jabber-chat--require-muc)
  (let ((acc romacs-jabber-chat--account)
        (room romacs-jabber-chat--peer))
    (romacs-jabber-rpc-request
     "muc.config_get" (romacs-jabber-rpc-object "account" acc "room" room)
     (lambda (res err)
       (cond
        (err (message "Room config failed: %s" (romacs-jabber-rpc-error-message err)))
        ((not (hash-table-p (gethash "form" res)))
         (message "Room %s returned no configuration form" room))
        (t
         (romacs-jabber-xdata-open
          (format "*jabber-muc-config:%s*" room)
          (gethash "form" res)
          (lambda (fields _action)
            (romacs-jabber-rpc-request
             "muc.config_set"
             (romacs-jabber-rpc-object "account" acc "room" room "fields" fields)
             (lambda (_r e)
               (if e (message "Config save failed: %s" (romacs-jabber-rpc-error-message e))
                 (message "Saved room config for %s" room)))))
          (lambda ()
            (romacs-jabber-rpc-request
             "muc.config_cancel" (romacs-jabber-rpc-object "account" acc "room" room))))))))))

(defun romacs-jabber-muc-invite (&optional mediated)
  "Invite a JID to the current MUC room.  With prefix arg MEDIATED, send mediated invite."
  (interactive "P")
  (romacs-jabber-chat--require-muc)
  (let ((jid (read-string "Invite JID: "))
        (reason (read-string "Reason (optional): ")))
    (romacs-jabber-rpc-request
     "muc.invite"
     (romacs-jabber-rpc-object
      "account" romacs-jabber-chat--account
      "room" romacs-jabber-chat--peer
      "jid" jid
      "mediated" (if mediated t :false)
      "reason" (if (string-empty-p reason) :omit reason))
     (romacs-jabber-chat--rpc-callback (format "Invite %s" jid)))))

(defun romacs-jabber-muc-toggle-bookmark ()
  "Add or update a XEP-0402 bookmark for the current MUC room."
  (interactive nil romacs-jabber-chat-mode)
  (romacs-jabber-chat--require-muc)
  (let ((name (read-string "Bookmark name: " (or romacs-jabber-chat--title romacs-jabber-chat--peer)))
        (auto (y-or-n-p "Autojoin on connect? ")))
    (romacs-jabber-rpc-request
     "bookmarks.set"
     (romacs-jabber-rpc-object
      "account" romacs-jabber-chat--account
      "jid" romacs-jabber-chat--peer
      "name" name
      "autojoin" (if auto t :false))
     (romacs-jabber-chat--rpc-callback "Save bookmark"))))

(defun romacs-jabber-muc-set-role ()
  "Set a participant's MUC role (visitor/participant/moderator/none)."
  (interactive nil romacs-jabber-chat-mode)
  (romacs-jabber-chat--require-muc)
  (let ((nick (completing-read "Participant nick: " (romacs-jabber-chat-participants (current-buffer)) nil nil))
        (role (completing-read "Role: " '("visitor" "participant" "moderator" "none") nil t))
        (reason (read-string "Reason (optional): ")))
    (romacs-jabber-rpc-request
     "muc.set_role"
     (romacs-jabber-rpc-object
      "account" romacs-jabber-chat--account "room" romacs-jabber-chat--peer
      "nick" nick "role" role "reason" (if (string-empty-p reason) :omit reason))
     (romacs-jabber-chat--rpc-callback (format "Set role %s=%s" nick role)))))

(defun romacs-jabber-muc-set-affiliation ()
  "Set a JID's MUC affiliation (owner/admin/member/outcast/none)."
  (interactive nil romacs-jabber-chat-mode)
  (romacs-jabber-chat--require-muc)
  (let ((jid (read-string "User bare JID: "))
        (aff (completing-read "Affiliation: " '("owner" "admin" "member" "outcast" "none") nil t))
        (reason (read-string "Reason (optional): ")))
    (romacs-jabber-rpc-request
     "muc.set_affiliation"
     (romacs-jabber-rpc-object
      "account" romacs-jabber-chat--account "room" romacs-jabber-chat--peer
      "jid" jid "affiliation" aff "reason" (if (string-empty-p reason) :omit reason))
     (romacs-jabber-chat--rpc-callback (format "Set affiliation %s=%s" jid aff)))))

(defun romacs-jabber-muc-affiliations-list (aff)
  "List MUC room members with affiliation AFF."
  (interactive
   (progn
     (romacs-jabber-chat--require-muc)
     (list (completing-read "List affiliation: " '("owner" "admin" "member" "outcast") nil t))))
  (romacs-jabber-chat--require-muc)
  (let ((room romacs-jabber-chat--peer))
    (romacs-jabber-rpc-request
     "muc.affiliations_list"
     (romacs-jabber-rpc-object "account" romacs-jabber-chat--account "room" room "affiliation" aff)
     (lambda (res err)
       (if err
           (message "Affiliation list failed: %s" (romacs-jabber-rpc-error-message err))
         (let ((buf (get-buffer-create (format "*jabber-affiliations:%s:%s*" room aff)))
               (items (gethash "items" res)))
           (with-current-buffer buf
             (special-mode)
             (let ((inhibit-read-only t))
               (erase-buffer)
               (insert (propertize (format "%s (%s): %d\n\n" room aff (length items)) 'face 'romacs-jabber-section))
               (dolist (it items)
                 (insert (format "  %-36s %s\n"
                                 (or (gethash "jid" it) "?")
                                 (or (gethash "reason" it) ""))))))
           (pop-to-buffer buf)))))))

(defun romacs-jabber-muc-kick ()
  "Kick a participant from the current MUC room."
  (interactive nil romacs-jabber-chat-mode)
  (romacs-jabber-chat--require-muc)
  (let ((nick (completing-read "Kick nick: " (romacs-jabber-chat-participants (current-buffer)) nil nil))
        (reason (read-string "Reason (optional): ")))
    (romacs-jabber-rpc-request
     "muc.kick"
     (romacs-jabber-rpc-object
      "account" romacs-jabber-chat--account "room" romacs-jabber-chat--peer
      "nick" nick "reason" (if (string-empty-p reason) :omit reason))
     (romacs-jabber-chat--rpc-callback (format "Kick %s" nick)))))

(defun romacs-jabber-muc-ban ()
  "Ban a JID from the current MUC room."
  (interactive nil romacs-jabber-chat-mode)
  (romacs-jabber-chat--require-muc)
  (let ((jid (read-string "Ban JID: "))
        (reason (read-string "Reason (optional): ")))
    (romacs-jabber-rpc-request
     "muc.ban"
     (romacs-jabber-rpc-object
      "account" romacs-jabber-chat--account "room" romacs-jabber-chat--peer
      "jid" jid "reason" (if (string-empty-p reason) :omit reason))
     (romacs-jabber-chat--rpc-callback (format "Ban %s" jid)))))

(defun romacs-jabber-muc-retract-by-occupant ()
  "Retract/moderate recent messages by an occupant in the current MUC room (XEP-0425)."
  (interactive nil romacs-jabber-chat-mode)
  (romacs-jabber-chat--require-muc)
  (let ((occ (completing-read "Retract messages by nick/occupant-id: "
                              (romacs-jabber-chat-participants (current-buffer)) nil nil))
        (reason (read-string "Moderation reason: " "Spam/Moderation")))
    (when (yes-or-no-p (format "Retract recent messages by %s in %s? " occ romacs-jabber-chat--peer))
      (romacs-jabber-rpc-request
       "muc.retract_by_occupant"
       (romacs-jabber-rpc-object
        "account" romacs-jabber-chat--account "room" romacs-jabber-chat--peer
        "occupant" occ "reason" reason)
       (lambda (res err)
         (if err
             (message "Retract by occupant failed: %s" (romacs-jabber-rpc-error-message err))
           (message "Requested moderation of %d message(s) by %s"
                    (or (gethash "requested" res) (gethash "retracted" res) 0) occ)))))))

(defun romacs-jabber-muc-leave ()
  "Leave the current MUC room."
  (interactive nil romacs-jabber-chat-mode)
  (romacs-jabber-chat--require-muc)
  (let ((reason (read-string "Leave reason (optional): ")))
    (romacs-jabber-rpc-request
     "muc.leave"
     (romacs-jabber-rpc-object
      "account" romacs-jabber-chat--account "room" romacs-jabber-chat--peer
      "reason" (if (string-empty-p reason) :omit reason))
     (romacs-jabber-chat--rpc-callback "Leave room"))))

(defun romacs-jabber-muc-handle-invite (params)
  "Handle incoming `muc.invite' event PARAMS with an interactive notification."
  (let ((acc (gethash "account" params))
        (from (gethash "from" params))
        (room (gethash "room" params))
        (reason (gethash "reason" params))
        (pw (gethash "password" params)))
    (when (and room (y-or-n-p (format "%s invited you to %s%s. Join now? "
                                      (or from "Someone") room
                                      (if (and reason (not (string-empty-p reason)))
                                          (format " (%s)" reason) ""))))
      (romacs-jabber-rpc-request
       "muc.join"
       (romacs-jabber-rpc-object "account" acc "room" room "password" (or pw :omit)))
      (romacs-jabber-chat-open acc room "groupchat"))))

(provide 'romacs-jabber-muc)
;;; romacs-jabber-muc.el ends here
