;;; romacs-jabber-roster.el --- Conversations & roster dashboard  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Author: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Native Romacs roster and conversations dashboard built on `romacs-list-mode'
;; (lisp/ui/romacs-list.el): deduplicated Unread, Rooms, Online, and Offline
;; sections, aligned columns, consistent tabular badges, live `/` filter, and
;; `C-c C-o` / `?` `keymap-popup' menu.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'keymap-popup)
(require 'romacs-list)
(require 'romacs-jabber-rpc)
(require 'romacs-jabber-look)
(require 'romacs-jabber-chat)

(declare-function romacs-jabber-search "romacs-jabber-search" (query &optional account peer))
(declare-function romacs-jabber-connect "romacs-jabber" (&optional account))
(declare-function romacs-jabber-disconnect "romacs-jabber" (&optional account))
(declare-function romacs-jabber-set-presence "romacs-jabber" (show &optional status))
(declare-function romacs-jabber-join-muc "romacs-jabber" (room &optional nick account))
(declare-function romacs-jabber-chat-with "romacs-jabber" (jid &optional account))
(declare-function romacs-jabber-console "romacs-jabber-console" ())
(declare-function romacs-jabber-get-info "romacs-jabber-info" (jid &optional account))
(declare-function romacs-jabber-disco-items "romacs-jabber-info" (jid &optional node account))
(declare-function romacs-jabber-vcard-edit "romacs-jabber-info" (&optional account))
(declare-function romacs-jabber-directory-search "romacs-jabber-info" (&optional service account))
(declare-function romacs-jabber-bookmarks "romacs-jabber-bookmarks" (&optional account))
(declare-function romacs-jabber-compose "romacs-jabber-chat" (recipients &optional subject account))

(defconst romacs-jabber-roster-buffer-name "*jabber-roster*"
  "Buffer name for the `romacs-jabber' roster & conversations dashboard.")

(defvar-local romacs-jabber-roster--data nil
  "Latest `roster.list' result hash table.")

(defvar-local romacs-jabber-roster--filter nil
  "Active substring filter applied to roster rows, or nil.")

(defvar-local romacs-jabber-roster--account-scope nil
  "Optional account bare JID restricting displayed roster rows, or nil for all.")

(defvar-local romacs-jabber-roster--show-offline t
  "When non-nil, show the Offline contacts group.")

(defvar-local romacs-jabber-roster--refresh-timer nil
  "Coalescing debounce timer preventing redraw floods during presence storms.")

(defvar-keymap romacs-jabber-roster-mode-map
  :doc "Keymap for `romacs-jabber-roster-mode'."
  :parent romacs-list-mode-map
  "RET" #'romacs-jabber-roster-open
  "n" #'romacs-jabber-roster-next
  "p" #'romacs-jabber-roster-previous
  "<down>" #'romacs-jabber-roster-next
  "<up>" #'romacs-jabber-roster-previous
  "<remap> <next-line>" #'romacs-jabber-roster-next
  "<remap> <previous-line>" #'romacs-jabber-roster-previous
  "c" #'romacs-jabber-chat-with
  "m" #'romacs-jabber-compose
  "j" #'romacs-jabber-join-muc
  "i" #'romacs-jabber-roster-info
  "I" #'romacs-jabber-roster-disco
  "V" #'romacs-jabber-vcard-edit
  "U" #'romacs-jabber-directory-search
  "a" #'romacs-jabber-roster-add-contact
  "R" #'romacs-jabber-roster-rename-contact
  "d" #'romacs-jabber-roster-remove-contact
  "A" #'romacs-jabber-roster-handle-subscription
  "x" #'romacs-jabber-roster-block-contact
  "b" #'romacs-jabber-roster-bookmarks
  "P" #'romacs-jabber-set-presence
  "s" #'romacs-jabber-roster-search
  "S" #'romacs-jabber-roster-toggle-account-scope
  "w" #'romacs-jabber-roster-chat-online
  "W" #'romacs-jabber-roster-switch-muc
  "/" #'romacs-jabber-roster-filter
  "L" #'romacs-jabber-roster-clear-filter
  "o" #'romacs-jabber-roster-toggle-offline
  "C" #'romacs-jabber-connect
  "D" #'romacs-jabber-disconnect
  "g" #'romacs-jabber-roster-refresh
  "X" #'romacs-jabber-console
  "C-c C-o" #'romacs-jabber-roster-menu
  "?" #'romacs-jabber-roster-menu
  "h" #'romacs-jabber-roster-menu)

(keymap-popup-annotate romacs-jabber-roster-mode-map
  romacs-jabber-roster-open "Open chat"
  romacs-jabber-chat-with "New chat"
  romacs-jabber-compose "Compose message"
  romacs-jabber-join-muc "Join MUC room"
  romacs-jabber-roster-chat-online "Switch online chat"
  romacs-jabber-roster-switch-muc "Switch MUC room"
  romacs-jabber-roster-info "Inspect JID info"
  romacs-jabber-roster-disco "Service discovery"
  romacs-jabber-vcard-edit "Edit own vCard"
  romacs-jabber-directory-search "Directory search"
  romacs-jabber-roster-add-contact "Add contact"
  romacs-jabber-roster-rename-contact "Rename contact"
  romacs-jabber-roster-remove-contact "Remove contact"
  romacs-jabber-roster-handle-subscription "Subscriptions"
  romacs-jabber-roster-block-contact "Block JID"
  romacs-jabber-roster-bookmarks "Bookmarks manager"
  romacs-jabber-set-presence "Set presence"
  romacs-jabber-roster-search "Search messages"
  romacs-jabber-roster-toggle-account-scope "Scope account"
  romacs-jabber-roster-filter "Filter roster"
  romacs-jabber-roster-toggle-offline "Toggle offline"
  romacs-jabber-connect "Connect"
  romacs-jabber-disconnect "Disconnect"
  romacs-jabber-roster-refresh "Refresh"
  romacs-jabber-console "XML console")

(defun romacs-jabber-roster-menu ()
  "Show the roster dashboard actions popup."
  (interactive nil romacs-jabber-roster-mode)
  (keymap-popup romacs-jabber-roster-mode-map))

(define-derived-mode romacs-jabber-roster-mode romacs-list-mode "Jabber-Roster"
  "Conversations and roster dashboard for `romacs-jabber'."
  (setq-local cursor-type nil
              header-line-format '(:eval (romacs-jabber-roster--header-line))
              romacs-list-redraw-function #'romacs-jabber-roster--redraw
              romacs-list-line-function #'romacs-jabber-roster--format-row
              romacs-list-group-kind nil
              romacs-list-empty-function #'romacs-jabber-roster--empty
              romacs-list-hint-function nil))

;;; Pure row building & formatting

(defun romacs-jabber-roster--header-line ()
  "Render calm semantic header line summarizing connected accounts and unread."
  (let* ((accounts (and (hash-table-p romacs-jabber-roster--data)
                        (gethash "accounts" romacs-jabber-roster--data)))
         (unread (and (hash-table-p romacs-jabber-roster--data)
                      (gethash "unread" romacs-jabber-roster--data)))
         (total (or (and (hash-table-p unread) (gethash "total" unread)) 0))
         (acc-str
          (if (null accounts)
              (propertize "No accounts configured" 'face 'romacs-jabber-muted)
            (mapconcat
             (lambda (a)
               (let ((st (gethash "state" a))
                     (jid (gethash "account" a)))
                 (concat
                  (romacs-jabber-look-presence-dot (if (equal st "connected") (or (gethash "show" a) "online") "offline"))
                  " "
                  (propertize jid 'face (if (equal st "connected") 'bold 'romacs-jabber-muted))
                  (if (equal st "connected") "" (propertize (format " (%s)" st) 'face 'romacs-jabber-presence-away)))))
             accounts " · ")))
         (badge (if (> total 0)
                    (concat (propertize " · " 'face 'romacs-jabber-muted)
                            (propertize (format "%d unread" total) 'face 'romacs-jabber-header-unread))
                  ""))
         (flt (if romacs-jabber-roster--filter
                  (propertize (format " · filter: %s" romacs-jabber-roster--filter)
                              'face 'romacs-jabber-state)
                "")))
    (concat "   " acc-str badge flt)))

(defun romacs-jabber-roster--matches-filter-p (item)
  "Return non-nil if roster ITEM matches active account scope and substring filter."
  (and (or (null romacs-jabber-roster--account-scope)
           (equal (gethash "account" item) romacs-jabber-roster--account-scope))
       (if (or (null romacs-jabber-roster--filter) (string-empty-p romacs-jabber-roster--filter))
           t
         (let ((needle (downcase romacs-jabber-roster--filter))
               (jid (downcase (or (gethash "jid" item) "")))
               (name (downcase (or (gethash "name" item) ""))))
           (or (string-match-p (regexp-quote needle) jid)
               (string-match-p (regexp-quote needle) name))))))

(defun romacs-jabber-roster--make-row (kind item conv-type)
  "Build a `romacs-list-mode' row plist from roster/room hash table ITEM."
  (let ((acc (gethash "account" item))
        (jid (gethash "jid" item)))
    (list :id (list kind acc jid)
          :kind kind
          :account acc
          :jid jid
          :conv-type conv-type
          :name (or (gethash "name" item) jid)
          :show (if (equal conv-type "groupchat")
                    (if (eq (gethash "joined" item) t) "online" "offline")
                  (or (gethash "show" item) "offline"))
          :status (or (gethash "status" item) (gethash "subject" item) "")
          :unread (or (gethash "unread" item) 0)
          :mentions (or (gethash "mentions" item) 0)
          :joined (eq (gethash "joined" item) t)
          :participants (or (gethash "participant_count" item) 0))))

(defun romacs-jabber-roster--build-rows (data)
  "Convert `roster.list' hash table DATA into deduplicated grouped rows."
  (when (hash-table-p data)
    (let* ((contacts (cl-remove-if-not #'romacs-jabber-roster--matches-filter-p
                                       (gethash "contacts" data)))
           (rooms (cl-remove-if-not #'romacs-jabber-roster--matches-filter-p
                                    (gethash "rooms" data)))
           (pending (gethash "pending_subscriptions" data))
           (all-rows (append (mapcar (lambda (r) (romacs-jabber-roster--make-row 'room r "groupchat")) rooms)
                             (mapcar (lambda (c) (romacs-jabber-roster--make-row 'contact c "chat")) contacts)))
           (unread-rows (cl-remove-if-not (lambda (r) (> (plist-get r :unread) 0)) all-rows))
           (read-rows (cl-remove-if (lambda (r) (> (plist-get r :unread) 0)) all-rows))
           (room-rows (cl-remove-if-not (lambda (r) (eq (plist-get r :kind) 'room)) read-rows))
           (online-rows (cl-remove-if-not (lambda (r)
                                            (and (eq (plist-get r :kind) 'contact)
                                                 (not (equal (plist-get r :show) "offline"))))
                                          read-rows))
           (offline-rows (cl-remove-if-not (lambda (r)
                                             (and (eq (plist-get r :kind) 'contact)
                                                  (equal (plist-get r :show) "offline")))
                                           read-rows))
           (out nil))
      (cl-flet ((add-section (id label rows)
                  (when rows
                    (when out
                      (push (list :id (list 'spacer id) :kind 'spacer) out))
                    (push (list :id id :kind 'section :label label) out)
                    (dolist (r rows) (push r out)))))
        (when pending
          (add-section 'sec-pending
                       (format "Pending Subscriptions (%d)" (length pending))
                       (mapcar (lambda (p)
                                 (list :id (list 'sub (gethash "account" p) (gethash "jid" p))
                                       :kind 'subscription
                                       :account (gethash "account" p)
                                       :jid (gethash "jid" p)
                                       :name (gethash "jid" p)
                                       :status (or (gethash "status" p) "wants to subscribe")))
                               pending)))
        (add-section 'sec-unread (format "Unread (%d)" (length unread-rows)) unread-rows)
        (add-section 'sec-rooms (format "Rooms (%d)" (length room-rows)) room-rows)
        (add-section 'sec-online (format "Online (%d)" (length online-rows)) online-rows)
        (when romacs-jabber-roster--show-offline
          (add-section 'sec-offline (format "Offline (%d)" (length offline-rows)) offline-rows)))
      (nreverse out))))

(defun romacs-jabber-roster--format-mention-cell (mentions)
  "Format fixed-width mention pill cell for MENTIONS."
  (if (> mentions 0)
      (propertize (format " @%d " mentions) 'face 'romacs-jabber-mention-badge)
    ""))

(defun romacs-jabber-roster--format-unread-cell (unread)
  "Format fixed-width unread pill cell for UNREAD."
  (if (> unread 0)
      (propertize (format " %d " unread) 'face 'romacs-jabber-unread-badge)
    ""))

(defun romacs-jabber-roster--format-row (row width)
  "Render one roster ROW at WIDTH columns with strict column alignment."
  (pcase (plist-get row :kind)
    ('spacer "")
    ('section
     (let ((rule (propertize " " 'face '(:strike-through t :inherit romacs-jabber-date-rule)
                             'display '(space :align-to right))))
       (concat "  "
               (propertize (plist-get row :label) 'face 'romacs-jabber-section)
               "  "
               rule)))
    ('subscription
     (format "  %s %s  %s"
             (propertize "?" 'face 'romacs-jabber-state)
             (propertize (plist-get row :jid) 'face 'bold)
             (propertize (plist-get row :status) 'face 'romacs-jabber-muted)))
    (_
     (let* ((is-room (eq (plist-get row :kind) 'room))
            (glyph (if is-room
                       (romacs-jabber-look-room-glyph (plist-get row :joined))
                     (romacs-jabber-look-presence-dot (plist-get row :show))))
            (unread (plist-get row :unread))
            (mentions (plist-get row :mentions))
            (name-face (cond
                        ((> unread 0) 'bold)
                        ((and (not is-room) (equal (plist-get row :show) "offline"))
                         'romacs-jabber-muted)
                        (t 'default)))
            (name (propertize (plist-get row :name) 'face name-face))
            (mention-cell (romacs-jabber-roster--format-mention-cell mentions))
            (unread-cell (romacs-jabber-roster--format-unread-cell unread))
            (clean-status (string-trim (replace-regexp-in-string "[\r\n\t]+" " " (or (plist-get row :status) ""))))
            (meta (propertize (truncate-string-to-width clean-status 60 nil nil "…")
                              'face 'romacs-jabber-muted))
            (name-col (min 34 (max 22 (/ (or width 80) 3)))))
       (romacs-list-cells
        (list (cons (lambda (_) (concat "  " glyph " " name)) name-col)
              (cons (lambda (_) mention-cell) 5)
              (cons (lambda (_) unread-cell) 5)
              (cons (lambda (_) meta) 'fill))
        row width)))))

(defun romacs-jabber-roster--empty ()
  "Empty-state text shown when no roster rows exist."
  (propertize
   (concat "\n  No contacts or rooms yet.\n  "
           (substitute-command-keys
            "\\[romacs-jabber-connect] connect · \\[romacs-jabber-chat-with] start chat · \\[romacs-jabber-join-muc] join room\n"))
   'face 'romacs-jabber-muted))

(defun romacs-jabber-roster--selectable-p (row)
  "Non-nil when roster ROW is an actionable item (not a section heading or spacer)."
  (and row (not (memq (plist-get row :kind) '(section spacer)))))

(defun romacs-jabber-roster--step (dir)
  "Move one selectable roster row in DIR (+1 down, -1 up), skipping headings.
Needed because `romacs-list-render' attaches `romacs-list-row' to every row
including section headings, so `romacs-list-next'/`previous' stop on them."
  (let ((origin (point))
        (moved nil))
    (while (not moved)
      (let ((before (point)))
        (if (> dir 0) (romacs-list-next 1) (romacs-list-previous 1))
        (cond
         ((= (point) before)
          (goto-char origin)
          (setq moved t))
         ((romacs-jabber-roster--selectable-p (romacs-list-row))
          (setq moved t)))))))

(defun romacs-jabber-roster-next (&optional n)
  "Move to the Nth next selectable contact, room, or subscription row."
  (interactive "p" romacs-jabber-roster-mode)
  (let ((dir (if (< (or n 1) 0) -1 1)))
    (dotimes (_ (abs (or n 1)))
      (romacs-jabber-roster--step dir))))

(defun romacs-jabber-roster-previous (&optional n)
  "Move to the Nth previous selectable contact, room, or subscription row."
  (interactive "p" romacs-jabber-roster-mode)
  (romacs-jabber-roster-next (- (or n 1))))

(defun romacs-jabber-roster--redraw (&optional _changed)
  "Redraw the roster buffer cleanly without marking it modified."
  (let ((rows (romacs-jabber-roster--build-rows romacs-jabber-roster--data)))
    (with-silent-modifications
      (romacs-list-render (current-buffer) rows))
    (when (and (romacs-list-row) (not (romacs-jabber-roster--selectable-p (romacs-list-row))))
      (romacs-jabber-roster--step 1))))

;;; Refresh & events

(defun romacs-jabber-roster-refresh ()
  "Fetch fresh roster, rooms, presence, and unread counts from the daemon."
  (interactive)
  (let ((buf (get-buffer romacs-jabber-roster-buffer-name)))
    (when (buffer-live-p buf)
      (romacs-jabber-rpc-request
       "roster.list" nil
       (lambda (res err)
         (cond
          (err (message "Roster refresh failed: %s" (romacs-jabber-rpc-error-message err)))
          ((and res (buffer-live-p buf))
           (with-current-buffer buf
             (setq romacs-jabber-roster--data res)
             (romacs-jabber-roster--redraw t)
             (force-mode-line-update)))))))))

(defun romacs-jabber-roster-schedule-refresh ()
  "Coalesce rapid daemon events into at most one roster redraw per 150 ms."
  (when-let* ((buf (get-buffer romacs-jabber-roster-buffer-name))
              ((buffer-live-p buf)))
    (with-current-buffer buf
      (unless romacs-jabber-roster--refresh-timer
        (setq romacs-jabber-roster--refresh-timer
              (run-at-time 0.15 nil
                           (lambda ()
                             (when (buffer-live-p buf)
                               (with-current-buffer buf
                                 (setq romacs-jabber-roster--refresh-timer nil))
                               (romacs-jabber-roster-refresh)))))))))

;;;###autoload
(defun romacs-jabber-roster ()
  "Open the `romacs-jabber' conversations & roster dashboard."
  (interactive)
  (let ((buf (get-buffer-create romacs-jabber-roster-buffer-name)))
    (with-current-buffer buf
      (unless (derived-mode-p 'romacs-jabber-roster-mode)
        (romacs-jabber-roster-mode)))
    (pop-to-buffer-same-window buf)
    (romacs-jabber-roster-refresh)
    buf))

;;; Row commands

(defun romacs-jabber-roster--current-row ()
  "Return the roster row plist at point, or signal a user error."
  (or (romacs-list-row)
      (user-error "No roster entry at point")))

(defun romacs-jabber-roster--default-account ()
  "Return the first configured/connected account bare JID."
  (or (when-let* ((data romacs-jabber-roster--data)
                  (accs (gethash "accounts" data))
                  (first (car accs)))
        (gethash "account" first))
      (when-let* ((first (car romacs-jabber-accounts)))
        (if (stringp first) first (car first)))
      (user-error "No Jabber account configured")))

(defun romacs-jabber-roster-open ()
  "Open the conversation at point, or act on a pending subscription."
  (interactive nil romacs-jabber-roster-mode)
  (let ((row (romacs-jabber-roster--current-row)))
    (pcase (plist-get row :kind)
      ('section (user-error "Move to a contact or room row"))
      ('subscription (romacs-jabber-roster-handle-subscription))
      (_
       (let* ((jid (plist-get row :jid))
              (type (plist-get row :conv-type))
              (is-pm (and (equal type "chat") (stringp jid) (string-match-p "/" jid))))
         (romacs-jabber-chat-open
          (plist-get row :account) jid type (plist-get row :name) nil nil is-pm))))))

(defun romacs-jabber-roster--rpc-callback (action &optional refresh-p)
  "Return an RPC callback reporting errors for ACTION, refreshing if REFRESH-P."
  (lambda (_res err)
    (if err
        (message "%s failed: %s" action (romacs-jabber-rpc-error-message err))
      (when refresh-p (romacs-jabber-roster-refresh)))))

(defun romacs-jabber-roster-add-contact ()
  "Add a contact JID with optional display name and request presence subscription."
  (interactive nil romacs-jabber-roster-mode)
  (let* ((acc (romacs-jabber-roster--default-account))
         (jid (string-trim (read-string "Contact JID: ")))
         (_ (unless (string-match-p "^[^[:space:]@]+@[^[:space:]@]+$" jid)
              (user-error "Invalid JID: %s" jid)))
         (name (string-trim (read-string "Display name (optional): "))))
    (romacs-jabber-rpc-request
     "roster.add"
     (romacs-jabber-rpc-object "account" acc "jid" jid
                               "name" (if (string-empty-p name) :omit name))
     (lambda (_r err)
       (if err (message "Add failed: %s" (romacs-jabber-rpc-error-message err))
         (message "Added %s" jid)
         (romacs-jabber-roster-refresh))))))

(defun romacs-jabber-roster-rename-contact ()
  "Rename the roster contact at point."
  (interactive nil romacs-jabber-roster-mode)
  (let ((row (romacs-jabber-roster--current-row)))
    (unless (eq (plist-get row :kind) 'contact)
      (user-error "Not a contact row"))
    (let ((name (read-string (format "New display name for %s: " (plist-get row :jid))
                             (plist-get row :name))))
      (romacs-jabber-rpc-request
       "roster.rename"
       (romacs-jabber-rpc-object "account" (plist-get row :account)
                                 "jid" (plist-get row :jid)
                                 "name" name)
       (romacs-jabber-roster--rpc-callback "Rename" t)))))

(defun romacs-jabber-roster-remove-contact ()
  "Remove the contact at point from the roster."
  (interactive nil romacs-jabber-roster-mode)
  (let ((row (romacs-jabber-roster--current-row)))
    (unless (eq (plist-get row :kind) 'contact)
      (user-error "Not a contact row"))
    (when (yes-or-no-p (format "Remove %s from roster? " (plist-get row :jid)))
      (romacs-jabber-rpc-request
       "roster.remove"
       (romacs-jabber-rpc-object "account" (plist-get row :account) "jid" (plist-get row :jid))
       (romacs-jabber-roster--rpc-callback "Remove" t)))))

(defun romacs-jabber-roster-handle-subscription ()
  "Approve or deny a pending subscription request at point."
  (interactive nil romacs-jabber-roster-mode)
  (let ((row (romacs-jabber-roster--current-row)))
    (unless (eq (plist-get row :kind) 'subscription)
      (user-error "Not a subscription request row"))
    (let* ((jid (plist-get row :jid))
           (acc (plist-get row :account))
           (action (completing-read (format "Subscription for %s: " jid)
                                    '("subscribed" "unsubscribed" "subscribe" "unsubscribe")
                                    nil t)))
      (romacs-jabber-rpc-request
       "roster.subscription"
       (romacs-jabber-rpc-object "account" acc "jid" jid "action" action)
       (romacs-jabber-roster--rpc-callback "Subscription" t)))))

(defun romacs-jabber-roster-block-contact ()
  "Block the contact JID at point via XEP-0191."
  (interactive nil romacs-jabber-roster-mode)
  (let ((row (romacs-jabber-roster--current-row)))
    (unless (and (memq (plist-get row :kind) '(contact subscription))
                 (stringp (plist-get row :jid)))
      (user-error "Not a contact row"))
    (when (yes-or-no-p (format "Block %s? " (plist-get row :jid)))
      (romacs-jabber-rpc-request
       "blocking.block"
       (romacs-jabber-rpc-object "account" (plist-get row :account) "jid" (plist-get row :jid))
       (lambda (_r err)
         (message "%s" (if err (romacs-jabber-rpc-error-message err) "Blocked")))))))

(defun romacs-jabber-roster-bookmarks ()
  "Open the interactive XEP-0402 bookmarks manager."
  (interactive nil romacs-jabber-roster-mode)
  (romacs-jabber-bookmarks (or romacs-jabber-roster--account-scope
                               (romacs-jabber-roster--default-account))))

(defun romacs-jabber-roster-info ()
  "Inspect aggregate entity info for the contact or room at point."
  (interactive nil romacs-jabber-roster-mode)
  (let ((row (romacs-jabber-roster--current-row)))
    (when (eq (plist-get row :kind) 'section)
      (user-error "Move to a contact or room row"))
    (romacs-jabber-get-info (plist-get row :jid) (plist-get row :account))))

(defun romacs-jabber-roster-disco ()
  "Browse XEP-0030 service discovery items for the row's JID or server domain."
  (interactive nil romacs-jabber-roster-mode)
  (let* ((acc (or romacs-jabber-roster--account-scope (romacs-jabber-roster--default-account)))
         (default-target (cadr (split-string acc "@")))
         (jid (read-string "Disco items JID: " default-target)))
    (romacs-jabber-disco-items jid nil acc)))

(defun romacs-jabber-roster-toggle-account-scope ()
  "Scope the roster view to one account, or cycle back to all accounts."
  (interactive nil romacs-jabber-roster-mode)
  (let* ((accs (mapcar (lambda (a) (gethash "account" a))
                       (and (hash-table-p romacs-jabber-roster--data)
                            (gethash "accounts" romacs-jabber-roster--data))))
         (pick (completing-read "Scope account: " (cons "All accounts" accs) nil t)))
    (setq romacs-jabber-roster--account-scope (if (equal pick "All accounts") nil pick))
    (romacs-jabber-roster--redraw t)
    (force-mode-line-update)))

(defun romacs-jabber-roster-chat-online ()
  "Quickly pick and open a chat with any online contact."
  (interactive)
  (let* ((buf (get-buffer romacs-jabber-roster-buffer-name))
         (data (and (buffer-live-p buf) (buffer-local-value 'romacs-jabber-roster--data buf)))
         (contacts (cl-remove-if (lambda (c) (equal (gethash "show" c) "offline"))
                                 (and (hash-table-p data) (gethash "contacts" data))))
         (choices (mapcar (lambda (c)
                            (cons (format "%s (%s)" (or (gethash "name" c) (gethash "jid" c)) (gethash "jid" c)) c))
                          contacts)))
    (unless choices (user-error "No online contacts"))
    (let* ((pick (completing-read "Chat online contact: " (mapcar #'car choices) nil t))
           (c (cdr (assoc pick choices))))
      (romacs-jabber-chat-open (gethash "account" c) (gethash "jid" c) "chat" (gethash "name" c)))))

(defun romacs-jabber-roster-switch-muc ()
  "Quickly pick and switch to a joined or bookmarked MUC room."
  (interactive)
  (let* ((buf (get-buffer romacs-jabber-roster-buffer-name))
         (data (and (buffer-live-p buf) (buffer-local-value 'romacs-jabber-roster--data buf)))
         (rooms (and (hash-table-p data) (gethash "rooms" data)))
         (choices (mapcar (lambda (r)
                            (cons (format "#%s (%s)" (or (gethash "name" r) (gethash "jid" r)) (gethash "jid" r)) r))
                          rooms)))
    (unless choices (user-error "No rooms available"))
    (let* ((pick (completing-read "Switch MUC room: " (mapcar #'car choices) nil t))
           (r (cdr (assoc pick choices))))
      (romacs-jabber-chat-open (gethash "account" r) (gethash "jid" r) "groupchat" (gethash "name" r)))))

(defun romacs-jabber-roster-search (query)
  "Search all Jabber messages using SQLite FTS5."
  (interactive "sSearch all chats: " romacs-jabber-roster-mode)
  (require 'romacs-jabber-search)
  (romacs-jabber-search query))

(defun romacs-jabber-roster--apply-filter (buf text)
  "Apply substring filter TEXT to roster BUF and redraw live."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (setq romacs-jabber-roster--filter (if (string-empty-p text) nil text))
      (romacs-jabber-roster--redraw t)
      (force-mode-line-update))))

(defun romacs-jabber-roster-filter ()
  "Live-filter roster rows as you type; `C-g' restores the previous filter."
  (interactive nil romacs-jabber-roster-mode)
  (let* ((buf (current-buffer))
         (prev (or romacs-jabber-roster--filter ""))
         (done nil))
    (unwind-protect
        (let ((text (minibuffer-with-setup-hook
                        (lambda ()
                          (add-hook 'after-change-functions
                                    (lambda (&rest _)
                                      (romacs-jabber-roster--apply-filter
                                       buf (minibuffer-contents-no-properties)))
                                    nil t))
                      (read-from-minibuffer "Filter roster: " prev))))
          (setq done t)
          (romacs-jabber-roster--apply-filter buf text))
      (unless done
        (romacs-jabber-roster--apply-filter buf prev)))))

(defun romacs-jabber-roster-clear-filter ()
  "Clear active roster filter."
  (interactive nil romacs-jabber-roster-mode)
  (setq romacs-jabber-roster--filter nil)
  (romacs-jabber-roster--redraw t)
  (force-mode-line-update))

(defun romacs-jabber-roster-toggle-offline ()
  "Toggle visibility of offline contacts in the roster."
  (interactive nil romacs-jabber-roster-mode)
  (setq romacs-jabber-roster--show-offline (not romacs-jabber-roster--show-offline))
  (romacs-jabber-roster--redraw t))

(provide 'romacs-jabber-roster)
;;; romacs-jabber-roster.el ends here
