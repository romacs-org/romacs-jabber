;;; romacs-jabber-info.el --- Info, Disco, vCard editor, AHC, Register & Directory  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Author: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Native Romacs UI surfaces for XMPP discovery and entity inspection:
;; - Aggregate entity info buffer (vCard, Disco, Ping RTT, Version, Time, Last Activity)
;; - Interactive XEP-0054 vCard editor
;; - Interactive XEP-0030 Service Discovery browser (`romacs-list-mode')
;; - XEP-0050 Ad-Hoc Commands, XEP-0077 Registration, and XEP-0055 Directory Search

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'keymap-popup)
(require 'romacs-jabber-rpc)
(require 'romacs-jabber-look)
(require 'romacs-jabber-xdata)

(require 'romacs-list nil t)

(declare-function romacs-jabber--pick-account "romacs-jabber" (&optional account))
(declare-function romacs-jabber-chat-open "romacs-jabber-chat" (account peer &optional type title))
(declare-function romacs-jabber-join-muc "romacs-jabber" (room &optional nick account))
(declare-function romacs-list-render "romacs-list" (buffer rows &optional width))
(declare-function romacs-list-row "romacs-list" ())
(declare-function romacs-list-cells "romacs-list" (columns row width &optional head live))

;;; Aggregate Info Buffer

(defvar-local romacs-jabber-info--account nil)
(defvar-local romacs-jabber-info--jid nil)
(defvar-local romacs-jabber-info--gen 0)
(defvar-local romacs-jabber-info--sections nil "Alist of (KEY . FORMATTED-STRING).")

(defvar-keymap romacs-jabber-info-mode-map
  :doc "Keymap for `romacs-jabber-info-mode'."
  :parent special-mode-map
  "g" #'romacs-jabber-info-refresh
  "p" #'romacs-jabber-info-ping-here
  "d" #'romacs-jabber-info-disco-items-here
  "x" #'romacs-jabber-info-ahc-here
  "C-c C-o" #'romacs-jabber-info-menu
  "?" #'romacs-jabber-info-menu)

(keymap-popup-annotate romacs-jabber-info-mode-map
  romacs-jabber-info-refresh "Refresh info"
  romacs-jabber-info-ping-here "Ping JID"
  romacs-jabber-info-disco-items-here "Browse disco items"
  romacs-jabber-info-ahc-here "Ad-hoc commands")

(defun romacs-jabber-info-menu ()
  "Show info buffer actions popup."
  (interactive nil romacs-jabber-info-mode)
  (keymap-popup romacs-jabber-info-mode-map))

(define-derived-mode romacs-jabber-info-mode special-mode "Jabber-Info"
  "Read-only aggregate XMPP entity info buffer."
  (setq-local truncate-lines nil word-wrap t
              header-line-format
              '(:eval (format "  Info: %s (%s)" (or romacs-jabber-info--jid "") (or romacs-jabber-info--account "")))))

(defun romacs-jabber-info--render (buf)
  "Render all collected info sections into BUF."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (let ((inhibit-read-only t)
            (pt (point)))
        (erase-buffer)
        (dolist (pair (reverse romacs-jabber-info--sections))
          (insert (propertize (car pair) 'face 'romacs-jabber-section) "\n"
                  (cdr pair) "\n\n"))
        (goto-char (min pt (point-max)))))))

(defun romacs-jabber-info--put (buf gen key text)
  "Record section KEY -> TEXT in BUF if GEN matches."
  (when (and (buffer-live-p buf)
             (= gen (buffer-local-value 'romacs-jabber-info--gen buf)))
    (with-current-buffer buf
      (setf (alist-get key romacs-jabber-info--sections nil nil #'equal) text)
      (romacs-jabber-info--render buf))))

(defun romacs-jabber-info--format-vcard (vc)
  "Format vCard hash table VC into readable lines."
  (let ((pairs (cl-remove-if-not
                (lambda (p) (and (cdr p) (not (string-empty-p (format "%s" (cdr p))))))
                `(("Full name" . ,(gethash "full_name" vc))
                  ("Nickname" . ,(gethash "nickname" vc))
                  ("Org" . ,(gethash "org" vc))
                  ("Title" . ,(gethash "title" vc))
                  ("Email" . ,(gethash "email" vc))
                  ("URL" . ,(gethash "url" vc))
                  ("About" . ,(gethash "desc" vc))))))
    (if pairs
        (mapconcat (lambda (p) (format "  %-10s %s" (propertize (car p) 'face 'romacs-jabber-muted) (cdr p))) pairs "\n")
      (propertize "  (empty vCard)" 'face 'romacs-jabber-muted))))

(defun romacs-jabber-info--format-disco (res)
  "Format `disco.info' result RES."
  (let ((ids (gethash "identities" res))
        (feats (gethash "features" res)))
    (concat
     (when ids
       (concat "  Identities: "
               (mapconcat (lambda (i) (format "%s/%s%s"
                                              (or (gethash "category" i) "?")
                                              (or (gethash "type" i) "?")
                                              (if-let* ((n (gethash "name" i))) (format " (%s)" n) "")))
                          ids ", ")
               "\n"))
     (format "  Features (%d): %s" (length feats) (string-join (or feats nil) ", ")))))

(defun romacs-jabber-info--query-resource (buf gen acc full-jid)
  "Fire version, ping, time, and last-activity queries for FULL-JID."
  (let ((prefix (format "Resource: %s" full-jid)))
    (romacs-jabber-rpc-request
     "info.version" (romacs-jabber-rpc-object "account" acc "jid" full-jid)
     (lambda (res _err)
       (when res
         (romacs-jabber-info--put
          buf gen (concat prefix " · Version")
          (format "  %s %s (%s)" (or (gethash "name" res) "?") (or (gethash "version" res) "") (or (gethash "os" res) ""))))))
    (romacs-jabber-rpc-request
     "info.ping" (romacs-jabber-rpc-object "account" acc "jid" full-jid)
     (lambda (res err)
       (romacs-jabber-info--put
        buf gen (concat prefix " · Ping")
        (if res (format "  RTT: %d ms" (or (gethash "rtt_ms" res) 0))
          (format "  %s" (romacs-jabber-rpc-error-message err))))))
    (romacs-jabber-rpc-request
     "info.time" (romacs-jabber-rpc-object "account" acc "jid" full-jid)
     (lambda (res _err)
       (when res
         (romacs-jabber-info--put
          buf gen (concat prefix " · Entity Time")
          (format "  UTC %s (offset %s)" (or (gethash "utc" res) "?") (or (gethash "tzo" res) ""))))))
    (romacs-jabber-rpc-request
     "info.last_activity" (romacs-jabber-rpc-object "account" acc "jid" full-jid)
     (lambda (res _err)
       (when res
         (romacs-jabber-info--put
          buf gen (concat prefix " · Idle")
          (format "  %d seconds%s" (or (gethash "seconds" res) 0)
                  (if-let* ((s (gethash "status" res)) ((not (string-empty-p s)))) (format " (%s)" s) ""))))))))

(defun romacs-jabber-info--fetch (buf acc jid)
  "Fire all aggregate info queries for JID on ACC into BUF."
  (let ((gen (with-current-buffer buf
               (setq romacs-jabber-info--sections nil
                     romacs-jabber-info--gen (1+ romacs-jabber-info--gen)))))
    (romacs-jabber-info--put buf gen "Entity" (format "  JID: %s\n  Account: %s" jid acc))
    (romacs-jabber-rpc-request
     "vcard.get" (romacs-jabber-rpc-object "account" acc "jid" jid)
     (lambda (res _err)
       (when-let* ((vc (and res (gethash "vcard" res))))
         (romacs-jabber-info--put buf gen "vCard" (romacs-jabber-info--format-vcard vc)))))
    (romacs-jabber-rpc-request
     "disco.info" (romacs-jabber-rpc-object "account" acc "jid" jid)
     (lambda (res _err)
       (when res
         (romacs-jabber-info--put buf gen "Service Discovery" (romacs-jabber-info--format-disco res)))))
    (romacs-jabber-rpc-request
     "info.last_activity" (romacs-jabber-rpc-object "account" acc "jid" jid)
     (lambda (res _err)
       (when res
         (romacs-jabber-info--put
          buf gen "Last Activity"
          (format "  %d seconds ago%s" (or (gethash "seconds" res) 0)
                  (if-let* ((s (gethash "status" res)) ((not (string-empty-p s)))) (format " — %s" s) ""))))))
    (if (string-match-p "/" jid)
        (romacs-jabber-info--query-resource buf gen acc jid)
      (romacs-jabber-rpc-request
       "info.resources" (romacs-jabber-rpc-object "account" acc "jid" jid)
       (lambda (res _err)
         (dolist (full (and res (gethash "resources" res)))
           (romacs-jabber-info--query-resource buf gen acc full)))))))

;;;###autoload
(defun romacs-jabber-get-info (jid &optional account)
  "Query aggregate XMPP info (vCard, disco, ping, version, time, idle) for JID."
  (interactive "sInspect JID: ")
  (let* ((acc (romacs-jabber--pick-account account))
         (buf (get-buffer-create (format "*jabber-info:%s*" jid))))
    (with-current-buffer buf
      (unless (derived-mode-p 'romacs-jabber-info-mode)
        (romacs-jabber-info-mode))
      (setq romacs-jabber-info--account acc
            romacs-jabber-info--jid jid))
    (pop-to-buffer buf)
    (romacs-jabber-info--fetch buf acc jid)
    buf))

(defun romacs-jabber-info-refresh ()
  "Re-query all info for the current info buffer."
  (interactive nil romacs-jabber-info-mode)
  (romacs-jabber-info--fetch (current-buffer) romacs-jabber-info--account romacs-jabber-info--jid))

(defun romacs-jabber-info-ping-here ()
  "Ping the JID shown in this info buffer."
  (interactive nil romacs-jabber-info-mode)
  (romacs-jabber-ping romacs-jabber-info--jid romacs-jabber-info--account))

(defun romacs-jabber-info-disco-items-here ()
  "Browse XEP-0030 disco items for this JID."
  (interactive nil romacs-jabber-info-mode)
  (romacs-jabber-disco-items romacs-jabber-info--jid nil romacs-jabber-info--account))

(defun romacs-jabber-info-ahc-here ()
  "List XEP-0050 Ad-Hoc Commands for this JID."
  (interactive nil romacs-jabber-info-mode)
  (romacs-jabber-ahc-list romacs-jabber-info--jid romacs-jabber-info--account))

;;; Direct entity query commands

;;;###autoload
(defun romacs-jabber-ping (jid &optional account)
  "Send an XEP-0199 XMPP ping to JID and report round-trip time."
  (interactive "sPing JID: ")
  (let ((acc (romacs-jabber--pick-account account)))
    (romacs-jabber-rpc-request
     "info.ping" (romacs-jabber-rpc-object "account" acc "jid" jid)
     (lambda (res err)
       (if err
           (message "Ping %s failed: %s" jid (romacs-jabber-rpc-error-message err))
         (message "Pong from %s: %d ms" jid (or (gethash "rtt_ms" res) 0)))))))

;;;###autoload
(defun romacs-jabber-version (jid &optional account)
  "Query XEP-0092 software version of JID."
  (interactive "sVersion of JID: ")
  (let ((acc (romacs-jabber--pick-account account)))
    (romacs-jabber-rpc-request
     "info.version" (romacs-jabber-rpc-object "account" acc "jid" jid)
     (lambda (res err)
       (if err
           (message "Version %s failed: %s" jid (romacs-jabber-rpc-error-message err))
         (message "%s runs %s %s (%s)" jid
                  (or (gethash "name" res) "?") (or (gethash "version" res) "") (or (gethash "os" res) "")))))))

;;;###autoload
(defun romacs-jabber-entity-time (jid &optional account)
  "Query XEP-0202 entity time of JID."
  (interactive "sTime of JID: ")
  (let ((acc (romacs-jabber--pick-account account)))
    (romacs-jabber-rpc-request
     "info.time" (romacs-jabber-rpc-object "account" acc "jid" jid)
     (lambda (res err)
       (if err
           (message "Time %s failed: %s" jid (romacs-jabber-rpc-error-message err))
         (message "%s time: %s (offset %s)" jid (or (gethash "utc" res) "?") (or (gethash "tzo" res) "")))))))

;;;###autoload
(defun romacs-jabber-last-activity (jid &optional account)
  "Query XEP-0012 last activity / idle time of JID."
  (interactive "sLast activity of JID: ")
  (let ((acc (romacs-jabber--pick-account account)))
    (romacs-jabber-rpc-request
     "info.last_activity" (romacs-jabber-rpc-object "account" acc "jid" jid)
     (lambda (res err)
       (if err
           (message "Last activity %s failed: %s" jid (romacs-jabber-rpc-error-message err))
         (message "%s last active %d seconds ago%s" jid (or (gethash "seconds" res) 0)
                  (if-let* ((s (gethash "status" res)) ((not (string-empty-p s)))) (format " (%s)" s) "")))))))

;;; XEP-0054 vCard Editor (via XData form)

(defun romacs-jabber-info--vcard-fields (vc)
  "Build XData field list and initial value table from vCard hash table VC."
  (let* ((mk (lambda (var label type vals)
               (romacs-jabber-rpc-object
                "var" var "label" label "type" type
                "values" (cl-remove-if-not #'stringp vals))))
         (fields (list
                  (funcall mk "full_name" "Full Name" "text-single" (list (gethash "full_name" vc)))
                  (funcall mk "nickname" "Nickname" "text-single" (list (gethash "nickname" vc)))
                  (funcall mk "given" "Given Name" "text-single" (list (gethash "given" vc)))
                  (funcall mk "family" "Family Name" "text-single" (list (gethash "family" vc)))
                  (funcall mk "org" "Organization" "text-single" (list (gethash "org" vc)))
                  (funcall mk "title" "Role / Title" "text-single" (list (gethash "title" vc)))
                  (funcall mk "url" "Website URL" "text-single" (list (gethash "url" vc)))
                  (funcall mk "emails" "Email addresses" "text-multi" (gethash "emails" vc))
                  (funcall mk "phones" "Phone numbers" "text-multi" (gethash "phones" vc))
                  (funcall mk "desc" "About" "text-single" (list (gethash "desc" vc)))))
         (initial (make-hash-table :test #'equal)))
    (dolist (f fields)
      (let ((var (gethash "var" f))
            (vals (gethash "values" f)))
        (puthash var (if (member var '("emails" "phones")) (or vals nil) (or (car vals) "")) initial)))
    (cons fields initial)))

;;;###autoload
(defun romacs-jabber-vcard-edit (&optional account)
  "Fetch and edit your own XEP-0054 vCard on ACCOUNT."
  (interactive)
  (let ((acc (romacs-jabber--pick-account account)))
    (romacs-jabber-rpc-request
     "vcard.get" (romacs-jabber-rpc-object "account" acc)
     (lambda (res err)
       (if err
           (message "Fetch own vCard failed: %s" (romacs-jabber-rpc-error-message err))
         (let* ((vc (or (gethash "vcard" res) (romacs-jabber-rpc-object)))
                (pair (romacs-jabber-info--vcard-fields vc))
                (fields (car pair))
                (initial (cdr pair))
                (form (romacs-jabber-rpc-object
                       "title" (format "Edit vCard (%s)" acc)
                       "instructions" (list "Edit your profile fields and press C-c C-c to publish.")
                       "fields" fields)))
           (romacs-jabber-xdata-open
            (format "*jabber-vcard-edit:%s*" acc)
            form
            (lambda (submitted _action)
              (let ((out (romacs-jabber-rpc-object))
                    (changed nil))
                (seq-doseq (f submitted)
                  (let* ((var (gethash "var" f))
                         (vals (append (gethash "values" f) nil))
                         (norm (if (member var '("emails" "phones")) vals (or (car vals) ""))))
                    (unless (equal norm (gethash var initial))
                      (setq changed t)
                      (puthash var (if (member var '("emails" "phones")) (vconcat vals) norm) out))))
                (if (not changed)
                    (message "No vCard changes to save")
                  (romacs-jabber-rpc-request
                   "vcard.set" (romacs-jabber-rpc-object "account" acc "vcard" out)
                   (lambda (_r e)
                     (if e
                         (message "vCard save failed: %s" (romacs-jabber-rpc-error-message e))
                       (message "vCard updated for %s" acc))))))))))))))

;;; XEP-0030 Service Discovery Browser

(defvar-local romacs-jabber-disco--account nil)
(defvar-local romacs-jabber-disco--jid nil)
(defvar-local romacs-jabber-disco--node nil)
(defvar-local romacs-jabber-disco--items nil)

(defvar-keymap romacs-jabber-disco-mode-map
  :doc "Keymap for `romacs-jabber-disco-mode'."
  :parent (if (boundp 'romacs-list-mode-map) romacs-list-mode-map special-mode-map)
  "RET" #'romacs-jabber-disco-open-item
  "i" #'romacs-jabber-disco-inspect-item
  "j" #'romacs-jabber-disco-join-item
  "x" #'romacs-jabber-disco-ahc-item
  "g" #'romacs-jabber-disco-refresh)

(define-derived-mode romacs-jabber-disco-mode romacs-list-mode "Jabber-Disco"
  "Interactive XEP-0030 Service Discovery items browser."
  (setq-local header-line-format
              '(:eval (format "  Disco: %s%s (%d items) · RET browse  i info  j join  x commands"
                              (or romacs-jabber-disco--jid "")
                              (if romacs-jabber-disco--node (format " [%s]" romacs-jabber-disco--node) "")
                              (length romacs-jabber-disco--items)))
              romacs-list-redraw-function #'romacs-jabber-disco--redraw
              romacs-list-line-function #'romacs-jabber-disco--format-row
              romacs-list-empty-function (lambda () (propertize "\n  No items discovered.\n" 'face 'romacs-jabber-muted))))

(defun romacs-jabber-disco--format-row (row width)
  "Format disco item ROW at WIDTH."
  (let ((jid (propertize (or (plist-get row :jid) "") 'face 'bold))
        (name (or (plist-get row :name) ""))
        (node (if-let* ((n (plist-get row :node))) (propertize (format " [%s]" n) 'face 'romacs-jabber-muted) "")))
    (if (fboundp 'romacs-list-cells)
        (romacs-list-cells (list (cons (lambda (_) (concat "  " jid)) 38)
                                 (cons (lambda (_) (concat name node)) 'fill))
                           row width)
      (format "  %-36s %s%s" jid name node))))

(defun romacs-jabber-disco--redraw (&optional _changed)
  "Render `romacs-jabber-disco--items' into the disco buffer."
  (let ((rows (mapcar (lambda (it)
                        (list :id (or (gethash "node" it) (gethash "jid" it))
                              :jid (gethash "jid" it)
                              :name (gethash "name" it)
                              :node (gethash "node" it)))
                      romacs-jabber-disco--items)))
    (if (fboundp 'romacs-list-render)
        (romacs-list-render (current-buffer) rows)
      (let ((inhibit-read-only t))
        (erase-buffer)
        (dolist (r rows)
          (insert (propertize (concat (romacs-jabber-disco--format-row r (window-width)) "\n")
                              'romacs-list-row r)))))))

(defun romacs-jabber-disco--row ()
  "Return disco item plist at point."
  (or (and (fboundp 'romacs-list-row) (romacs-list-row))
      (get-text-property (pos-bol) 'romacs-list-row)
      (user-error "No disco item at point")))

(defun romacs-jabber-disco-open-item ()
  "Drill into the disco item at point (or execute if it is an Ad-Hoc Command)."
  (interactive nil romacs-jabber-disco-mode)
  (let ((row (romacs-jabber-disco--row)))
    (if (equal romacs-jabber-disco--node "http://jabber.org/protocol/commands")
        (romacs-jabber-ahc-execute (plist-get row :jid) (plist-get row :node) romacs-jabber-disco--account)
      (romacs-jabber-disco-items (plist-get row :jid) (plist-get row :node) romacs-jabber-disco--account))))

(defun romacs-jabber-disco-inspect-item ()
  "Inspect info for the disco item at point."
  (interactive nil romacs-jabber-disco-mode)
  (romacs-jabber-get-info (plist-get (romacs-jabber-disco--row) :jid) romacs-jabber-disco--account))

(defun romacs-jabber-disco-join-item ()
  "Join the disco item at point as a MUC room."
  (interactive nil romacs-jabber-disco-mode)
  (romacs-jabber-join-muc (plist-get (romacs-jabber-disco--row) :jid) nil romacs-jabber-disco--account))

(defun romacs-jabber-disco-ahc-item ()
  "List Ad-Hoc Commands on the disco item at point."
  (interactive nil romacs-jabber-disco-mode)
  (romacs-jabber-ahc-list (plist-get (romacs-jabber-disco--row) :jid) romacs-jabber-disco--account))

(defun romacs-jabber-disco-refresh ()
  "Refresh current disco items buffer."
  (interactive nil romacs-jabber-disco-mode)
  (romacs-jabber-disco-items romacs-jabber-disco--jid romacs-jabber-disco--node romacs-jabber-disco--account))

;;;###autoload
(defun romacs-jabber-disco-items (jid &optional node account)
  "Browse XEP-0030 disco items at JID (and optional NODE) on ACCOUNT."
  (interactive "sDisco items JID: ")
  (let* ((acc (romacs-jabber--pick-account account))
         (buf (get-buffer-create (format "*jabber-disco:%s*" jid))))
    (with-current-buffer buf
      (unless (derived-mode-p 'romacs-jabber-disco-mode)
        (romacs-jabber-disco-mode))
      (setq romacs-jabber-disco--account acc
            romacs-jabber-disco--jid jid
            romacs-jabber-disco--node node))
    (pop-to-buffer buf)
    (romacs-jabber-rpc-request
     "disco.items" (romacs-jabber-rpc-object "account" acc "jid" jid "node" (or node :omit))
     (lambda (res err)
       (cond
        (err (message "Disco items failed: %s" (romacs-jabber-rpc-error-message err)))
        ((buffer-live-p buf)
         (with-current-buffer buf
           (setq romacs-jabber-disco--items (gethash "items" res))
           (romacs-jabber-disco--redraw t)
           (force-mode-line-update))))))))

;;; XEP-0050 Ad-Hoc Commands

;;;###autoload
(defun romacs-jabber-ahc-list (jid &optional account)
  "List XEP-0050 Ad-Hoc Commands on JID."
  (interactive "sAd-Hoc Commands JID: ")
  (romacs-jabber-disco-items jid "http://jabber.org/protocol/commands" account))

(defun romacs-jabber-ahc--handle-stage (acc jid node res)
  "Display an Ad-Hoc Command stage RES or report completion."
  (let* ((status (gethash "status" res))
         (sid (gethash "sessionid" res))
         (form (or (gethash "form" res)
                   (romacs-jabber-rpc-object "title" (format "%s (%s)" node jid) "fields" nil)))
         (notes (gethash "notes" res))
         (actions (gethash "actions" res))
         (default-action (or (gethash "default_action" res) (car actions) "complete"))
         (buf-name (format "*jabber-ahc:%s:%s:%s%s*"
                           acc jid node (if sid (concat ":" sid) ""))))
    (cond
     ((equal status "executing")
      (romacs-jabber-xdata-open
       buf-name
       form
       (lambda (fields action)
         (romacs-jabber-rpc-request
          "ahc.execute"
          (romacs-jabber-rpc-object
           "account" acc "jid" jid "node" node "sessionid" sid
           "action" (or action default-action)
           "fields" (if (> (length fields) 0) fields :omit))
          (lambda (r2 e2)
            (if e2
                (message "Command failed: %s" (romacs-jabber-rpc-error-message e2))
              (romacs-jabber-ahc--handle-stage acc jid node r2)))))
       (lambda ()
         (romacs-jabber-rpc-request
          "ahc.execute"
          (romacs-jabber-rpc-object "account" acc "jid" jid "node" node "sessionid" sid "action" "cancel")))
       actions notes default-action))
     (t
      (when-let* ((b (get-buffer buf-name)))
        (kill-buffer b))
      (let ((note-str (mapconcat (lambda (n) (or (gethash "text" n) "")) notes "; ")))
        (message "Command %s %s%s" node (or status "done")
                 (if (string-empty-p note-str) "" (concat ": " note-str))))))))

;;;###autoload
(defun romacs-jabber-ahc-execute (jid node &optional account)
  "Execute XEP-0050 Ad-Hoc Command NODE on JID."
  (interactive "sTarget JID: \nsCommand node: ")
  (let ((acc (romacs-jabber--pick-account account)))
    (romacs-jabber-rpc-request
     "ahc.execute" (romacs-jabber-rpc-object "account" acc "jid" jid "node" node "action" "execute")
     (lambda (res err)
       (if err
           (message "Ad-hoc command failed: %s" (romacs-jabber-rpc-error-message err))
         (romacs-jabber-ahc--handle-stage acc jid node res))))))

;;; XEP-0077 In-Band Registration

;;;###autoload
(defun romacs-jabber-register (jid &optional account)
  "Fetch and submit an XEP-0077 registration form for JID."
  (interactive "sRegister with service JID: ")
  (let ((acc (romacs-jabber--pick-account account)))
    (romacs-jabber-rpc-request
     "register.get" (romacs-jabber-rpc-object "account" acc "jid" jid)
     (lambda (res err)
       (if err
           (message "Registration form failed: %s" (romacs-jabber-rpc-error-message err))
         (let ((use-xdata (eq (gethash "use_xdata" res) t)))
           (romacs-jabber-xdata-open
            (format "*jabber-register:%s*" jid)
            (gethash "form" res)
            (lambda (fields _action)
              (romacs-jabber-rpc-request
               "register.submit"
               (romacs-jabber-rpc-object "account" acc "jid" jid "use_xdata" (if use-xdata t :false) "fields" fields)
               (lambda (_r e)
                 (if e
                     (message "Registration failed: %s" (romacs-jabber-rpc-error-message e))
                   (message "Registration submitted to %s" jid))))))))))))

;;;###autoload
(defun romacs-jabber-unregister (jid &optional account)
  "Cancel XEP-0077 registration on JID."
  (interactive "sUnregister from JID: ")
  (when (yes-or-no-p (format "Remove registration from %s? " jid))
    (let ((acc (romacs-jabber--pick-account account)))
      (romacs-jabber-rpc-request
       "register.remove" (romacs-jabber-rpc-object "account" acc "jid" jid)
       (lambda (_r err)
         (if err
             (message "Unregister failed: %s" (romacs-jabber-rpc-error-message err))
           (message "Unregistered from %s" jid)))))))

;;; XEP-0055 Jabber Directory Search

;;;###autoload
(defun romacs-jabber-directory-search (&optional service account)
  "Search an XEP-0055 user directory SERVICE."
  (interactive "sDirectory service JID (blank for server default): ")
  (let ((acc (romacs-jabber--pick-account account))
        (srv (if (and service (not (string-empty-p service))) service :omit)))
    (romacs-jabber-rpc-request
     "directory.get" (romacs-jabber-rpc-object "account" acc "jid" srv)
     (lambda (res err)
       (if err
           (message "Directory form failed: %s" (romacs-jabber-rpc-error-message err))
         (let ((target (gethash "jid" res))
               (use-xdata (eq (gethash "use_xdata" res) t)))
           (romacs-jabber-xdata-open
            (format "*jabber-directory:%s*" target)
            (gethash "form" res)
            (lambda (fields _action)
              (romacs-jabber-rpc-request
               "directory.search"
               (romacs-jabber-rpc-object "account" acc "jid" target "use_xdata" (if use-xdata t :false) "fields" fields)
               (lambda (r2 e2)
                 (if e2
                     (message "Directory search failed: %s" (romacs-jabber-rpc-error-message e2))
                   (romacs-jabber-info--show-directory-results acc target r2))))))))))))

(defun romacs-jabber-info--show-directory-results (acc target res)
  "Show XEP-0055 search results RES in a clickable buffer."
  (let ((buf (get-buffer-create (format "*jabber-directory-results:%s*" target)))
        (items (gethash "items" res)))
    (with-current-buffer buf
      (special-mode)
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (propertize (format "Directory results from %s (%d hits)\n\n" target (length items))
                            'face 'romacs-jabber-section))
        (dolist (it items)
          (let ((jid (car (gethash "jid" it)))
                (nick (car (gethash "nick" it)))
                (first (car (gethash "first" it)))
                (last (car (gethash "last" it))))
            (if jid
                (insert-text-button
                 (format "  %-34s %s %s %s\n" jid (or nick "") (or first "") (or last ""))
                 'action (lambda (_) (romacs-jabber-chat-open acc jid "chat"))
                 'follow-link t)
              (insert (format "  %S\n" it)))))))
    (pop-to-buffer buf)))

(provide 'romacs-jabber-info)
;;; romacs-jabber-info.el ends here
