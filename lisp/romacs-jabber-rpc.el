;;; romacs-jabber-rpc.el --- JSON-RPC client for romacs-jabber  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Author: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Thin adapter from romacs-jabber's callback API onto Romacs's shared
;; `romacs-service' client (CONTRACT.md).  `romacs-service' owns the
;; AF_UNIX socket, NDJSON framing, the `hello' handshake, the cold-start
;; request queue, deadlines and backoff reconnect; this file only supplies
;; the service spec, the `accounts.configure' readiness gate, JSON null
;; mapping and the romacs-jabber hooks.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'auth-source)
(require 'romacs-service)
;; `keeper' supervision; a Romacs without it supervises as `child'.
(require 'romacs-service-keeper nil t)

(declare-function romacs-keeper-program "romacs-keeper" ())

(defvar romacs-jabber-program nil
  "Path to the `romacs-jabber-daemon' executable, or nil to auto-detect.")

(defvar romacs-jabber-accounts nil
  "Configured XMPP accounts list.
Each entry is either a JID string or (JID . PLIST/ALIST) supporting
`:password' (string or 0-arg function), `:resource', `:server', `:port',
`:connection-type', `:auto-connect', `:proxy' (plist/alist with `:type',
`:host', `:port', optional `:username'/`:password'), `:verify-tls', and
`:connect-timeout'.")

(defcustom romacs-jabber-invalid-certificate-servers nil
  "List of server domains allowed to connect with unverified TLS certificates."
  :type '(repeat string)
  :group 'romacs-jabber)

(defcustom romacs-jabber-connection-timeout 15000
  "Default TCP/TLS connection timeout in milliseconds."
  :type 'natnum
  :group 'romacs-jabber)

(defvar romacs-jabber-default-resource "romacs"
  "Default XMPP resource name when an account does not specify one.")

(defvar romacs-jabber-event-functions nil
  "Abnormal hook called with (METHOD PARAMS) for each daemon push event.")

(defvar romacs-jabber-reconnect-functions nil
  "Hook run with no arguments after reconnecting to the daemon.")

(defvar romacs-jabber-disconnect-functions nil
  "Hook run with no arguments when a ready daemon connection drops.")

(defconst romacs-jabber-rpc--service-name 'jabber
  "Name of the romacs-jabber daemon in the `romacs-service' registry.")

(defvar romacs-jabber-rpc--was-connected nil
  "Non-nil once the daemon connection reached `ready' since the last close.")

(defconst romacs-jabber-rpc--install-hint
  "run `make build' in romacs-jabber or set `romacs-jabber-program'"
  "How to provide a missing or unbuilt daemon.")

(defvar romacs-jabber-rpc--cold-start-attempts 7
  "Failed attempts before a first connect gives up (about 15s of backoff).")

(defvar romacs-jabber-rpc--abort-error nil
  "Error plist given to requests failed by an aborted cold start, while aborting.")

(defvar romacs-jabber-rpc--lib-dir
  (and load-file-name (file-name-directory load-file-name))
  "Directory containing `romacs-jabber-rpc.el' for sibling daemon discovery.")

(defun romacs-jabber-rpc--valid-supervise (mode)
  "Return supervise MODE as `romacs-service' accepts it, or signal an error."
  (if (fboundp 'romacs-service-core-check-supervise)
      (romacs-service-core-check-supervise mode romacs-jabber-rpc--service-name)
    ;; A Romacs before `romacs-service-core-check-supervise'.
    (romacs-service-spec-supervise
     (romacs-service-core-make-spec romacs-jabber-rpc--service-name (list :supervise mode)))))

(defun romacs-jabber-rpc--default-supervise ()
  "`keeper' when this session may run a keeper, else `child'.
A keeper needs `romacs-service-keeper' loaded, `romacs-keeper-enabled'
and the keeper executable."
  (if (and (featurep 'romacs-service-keeper)
           (bound-and-true-p romacs-keeper-enabled)
           (file-executable-p (romacs-keeper-program)))
      'keeper
    'child))

(defun romacs-jabber-rpc--set-supervise (symbol value)
  "Set SYMBOL to VALUE once valid and apply it to the daemon service when idle."
  (set-default symbol (romacs-jabber-rpc--valid-supervise value))
  (when-let* ((svc (romacs-service-get romacs-jabber-rpc--service-name)))
    (romacs-jabber-rpc--sync-supervise svc)))

(defcustom romacs-jabber-service-supervise (romacs-jabber-rpc--default-supervise)
  "How Romacs runs the `romacs-jabber' daemon.
`keeper' starts it under the session's keeper, so it outlives the
editor's restart and a restarted editor adopts it; `child' starts it as a
session-owned child process; either starts it only when no live socket
answers.  `external' only connects to a daemon the user runs (for example
a `systemd --user' unit).  Other values are passed through to
`romacs-service' as its `:supervise'.  The default is `keeper' when the
session may run a keeper (`romacs-jabber-rpc--default-supervise'), else
`child'.  A change applies at once to a stopped or failed service, and to
a live one when it next stops; a live connection is never torn down for it."
  :type '(choice (const :tag "Keeper-held daemon, outlives restarts" keeper)
                 (const :tag "Session-owned child process" child)
                 (const :tag "User-managed daemon" external)
                 (symbol :tag "Other romacs-service mode"))
  :initialize #'custom-initialize-default
  :set #'romacs-jabber-rpc--set-supervise
  :group 'romacs-jabber)

(defcustom romacs-jabber-request-timeout nil
  "Seconds before an unanswered daemon request fails, or nil for no limit.
Queued requests count from when they were queued.  The default is nil
because some calls, such as `history.import', reply only when done.
Each request reads it when sent, so a change never disturbs the connection."
  :type '(choice (const :tag "No limit" nil) number)
  :group 'romacs-jabber)

;;; Paths & JSON helpers

(defun romacs-jabber-rpc-socket-path ()
  "Return the Unix socket path of the `romacs-jabber' daemon."
  (or (getenv "ROMACS_JABBER_SOCKET")
      (let ((runtime (or (getenv "XDG_RUNTIME_DIR") temporary-file-directory)))
        (expand-file-name "romacs/services/jabber.sock" runtime))))

(defun romacs-jabber-rpc--program ()
  "Locate the `romacs-jabber-daemon' executable, or nil when missing."
  (let* ((repo-bin (and romacs-jabber-rpc--lib-dir
                        (expand-file-name "../bin/romacs-jabber-daemon"
                                          romacs-jabber-rpc--lib-dir)))
         (xdg-data (or (getenv "XDG_DATA_HOME") (expand-file-name "~/.local/share")))
         (xdg-bin (expand-file-name "romacs-jabber/bin/romacs-jabber-daemon" xdg-data)))
    (cond
     ((and romacs-jabber-program (file-executable-p romacs-jabber-program))
      romacs-jabber-program)
     ((and repo-bin (file-executable-p repo-bin)) repo-bin)
     ((executable-find "romacs-jabber-daemon"))
     ((file-executable-p xdg-bin) xdg-bin)
     (t nil))))

(defun romacs-jabber-rpc-object (&rest pairs)
  "Construct a JSON object hash table from alternating string keys and values.
Pairs whose value is `:omit' are left out."
  (let ((ht (make-hash-table :test #'equal)))
    (cl-loop for (k v) on pairs by #'cddr
             when (not (eq v :omit))
             do (puthash k v ht))
    ht))

(defun romacs-jabber-rpc--error (kind message)
  "Construct a synthetic JSON-RPC error hash table with KIND and MESSAGE."
  (romacs-jabber-rpc-object
   "code" -32603
   "message" message
   "data" (romacs-jabber-rpc-object "kind" kind)))

(defun romacs-jabber-rpc--wire-value (value)
  "Return a copy of VALUE for `json-serialize' with nil sent as JSON null.
Recurses into hash tables and vectors; leaves VALUE itself untouched."
  (cond
   ((null value) :null)
   ((hash-table-p value)
    (let ((copy (make-hash-table :test #'equal :size (hash-table-count value))))
      (maphash (lambda (k v) (puthash k (romacs-jabber-rpc--wire-value v) copy)) value)
      copy))
   ((vectorp value) (vconcat (mapcar #'romacs-jabber-rpc--wire-value value)))
   (t value)))

(defun romacs-jabber-rpc--wire-params (params)
  "Return request PARAMS ready for the wire, or nil when PARAMS is nil."
  (and params (romacs-jabber-rpc--wire-value params)))

(defun romacs-jabber-rpc--from-wire (value)
  "Return freshly decoded JSON VALUE with JSON null (`:null') as nil.
Rewrites hash tables and lists in place: VALUE must be owned by the caller."
  (cond
   ((eq value :null) nil)
   ((hash-table-p value)
    (maphash (lambda (k v) (puthash k (romacs-jabber-rpc--from-wire v) value)) value)
    value)
   ((consp value)
    (cl-loop for cell on value
             do (setcar cell (romacs-jabber-rpc--from-wire (car cell))))
    value)
   (t value)))

;;; Account config expansion

(defun romacs-jabber-rpc--opt-get (spec key)
  "Read KEY from SPEC whether SPEC is a plist or an alist."
  (cond
   ((null spec) nil)
   ((consp (car spec)) (cdr (assq key spec)))
   (t (plist-get spec key))))

(defun romacs-jabber-rpc--resolve-password (jid spec)
  "Resolve password for JID from SPEC or `auth-source', without persisting it."
  (let ((raw (romacs-jabber-rpc--opt-get spec :password)))
    (cond
     ((functionp raw) (funcall raw))
     ((and (stringp raw) (not (string-empty-p raw))) raw)
     (t
      (let* ((parts (split-string jid "@"))
             (user (car parts))
             (host (cadr parts))
             (found (car (auth-source-search :host host :user user :max 1)))
             (secret (plist-get found :secret)))
        (cond
         ((functionp secret) (funcall secret))
         ((stringp secret) secret)
         (t "")))))))

(defun romacs-jabber-rpc--proxy-wire (proxy)
  "Encode account PROXY plist/alist into a JSON object, or `:omit'.
Any non-nil PROXY is forwarded verbatim to the daemon so malformed proxy
settings fail loudly rather than silently falling back to direct TCP."
  (cond
   ((null proxy) :omit)
   ((listp proxy)
    (let ((type (or (romacs-jabber-rpc--opt-get proxy :type) 'socks5))
          (host (romacs-jabber-rpc--opt-get proxy :host))
          (port (romacs-jabber-rpc--opt-get proxy :port))
          (user (romacs-jabber-rpc--opt-get proxy :username))
          (pass (romacs-jabber-rpc--opt-get proxy :password)))
      (romacs-jabber-rpc-object
       "type" (if (symbolp type) (symbol-name type) type)
       "host" (or host :omit)
       "port" (or port :omit)
       "username" (or user :omit)
       "password" (or pass :omit))))
   (t (romacs-jabber-rpc-object "invalid" t))))

(defun romacs-jabber-rpc--account-wire (entry)
  "Convert one `romacs-jabber-accounts' ENTRY to a daemon configure hash table."
  (let* ((jid (if (stringp entry) entry (car entry)))
         (spec (if (stringp entry) nil (cdr entry)))
         (domain (cadr (split-string jid "@")))
         (pw (romacs-jabber-rpc--resolve-password jid spec))
         (res (or (romacs-jabber-rpc--opt-get spec :resource)
                  romacs-jabber-default-resource))
         (srv (or (romacs-jabber-rpc--opt-get spec :server)
                  (romacs-jabber-rpc--opt-get spec :network-server)))
         (port (romacs-jabber-rpc--opt-get spec :port))
         (ctype (romacs-jabber-rpc--opt-get spec :connection-type))
         (auto (romacs-jabber-rpc--opt-get spec :auto-connect))
         (proxy (romacs-jabber-rpc--opt-get spec :proxy))
         (v-opt (romacs-jabber-rpc--opt-get spec :verify-tls))
         (verify (cond
                  ((eq v-opt :false) :false)
                  ((and (plist-member spec :verify-tls) (null v-opt)) :false)
                  ((member (or srv domain) romacs-jabber-invalid-certificate-servers) :false)
                  (t t)))
         (timeout (or (romacs-jabber-rpc--opt-get spec :connect-timeout)
                      romacs-jabber-connection-timeout)))
    (romacs-jabber-rpc-object
     "jid" jid
     "password" (or pw "")
     "resource" res
     "server" (or srv :omit)
     "port" (or port :omit)
     "connection_type" (if ctype (symbol-name ctype) :omit)
     "auto_connect" (if auto t :false)
     "proxy" (romacs-jabber-rpc--proxy-wire proxy)
     "verify_tls" verify
     "connect_timeout" timeout)))

(defun romacs-jabber-rpc-configure-params ()
  "Build the `accounts.configure' JSON params from `romacs-jabber-accounts'."
  (romacs-jabber-rpc-object
   "accounts"
   (vconcat (mapcar #'romacs-jabber-rpc--account-wire romacs-jabber-accounts))))

;;; Errors

(defun romacs-jabber-rpc--plist-error-p (err)
  "Return non-nil when ERR is a `romacs-service' error plist."
  (and (consp err) (keywordp (car err))))

(defun romacs-jabber-rpc-error-message (err)
  "Extract a human-readable message string from RPC error ERR of any type.
ERR may be a JSON-RPC error hash table, a `romacs-service' error plist
\(:kind KIND :message MESSAGE), a string or any other object."
  (cond
   ((hash-table-p err) (format "%s" (or (gethash "message" err) (gethash "code" err) err)))
   ((romacs-jabber-rpc--plist-error-p err)
    (format "%s" (or (plist-get err :message) (plist-get err :kind) err)))
   ((stringp err) err)
   (t (format "%s" err))))

(defun romacs-jabber-rpc-error-kind (err)
  "Return the error kind string from RPC error ERR, or nil.
Daemon errors carry it in `data.kind'; `romacs-service' errors in `:kind'."
  (cond
   ((hash-table-p err)
    (let ((data (gethash "data" err)))
      (and (hash-table-p data) (gethash "kind" data))))
   ((romacs-jabber-rpc--plist-error-p err)
    (let ((kind (plist-get err :kind)))
      (if (symbolp kind) (and kind (symbol-name kind)) kind)))))

;;; Service spec & callbacks

(defun romacs-jabber-rpc--lifecycle-hook (old new was-ready)
  "Return the hook to run when the daemon moves from phase OLD to NEW.
WAS-READY is non-nil when an earlier connection reached `ready'."
  (cond
   ((and (eq new 'ready) was-ready) 'romacs-jabber-reconnect-functions)
   ((and (eq old 'ready) (memq new '(reconnecting failed)))
    'romacs-jabber-disconnect-functions)))

(defun romacs-jabber-rpc--cold-start-exhausted-p (new attempt was-ready cap)
  "Return non-nil when a first connect entering phase NEW has failed CAP times.
ATTEMPT counts failures so far; WAS-READY is non-nil after any success."
  (and (eq new 'reconnecting) (not was-ready) (>= attempt cap)))

(defun romacs-jabber-rpc--cold-start-error (status)
  "Return the error plist for a daemon that never became ready, from STATUS."
  (list :kind 'unavailable
        :message (format "romacs-jabber daemon did not start (%s); %s"
                         (romacs-jabber-rpc-error-message (plist-get status :last-error))
                         romacs-jabber-rpc--install-hint)))

(defun romacs-jabber-rpc--abort-cold-start (svc)
  "Stop SVC and its child after a failed cold start, failing queued requests."
  (let ((romacs-jabber-rpc--abort-error
         (romacs-jabber-rpc--cold-start-error (romacs-service-status svc))))
    (message "%s" (plist-get romacs-jabber-rpc--abort-error :message))
    (romacs-service-close svc t)))

(defun romacs-jabber-rpc--on-state (svc old new)
  "Track readiness and run romacs-jabber hooks for SVC moving from OLD to NEW.
A first connect that keeps failing is stopped instead of retried forever."
  (let ((was-ready romacs-jabber-rpc--was-connected))
    (setq romacs-jabber-rpc--was-connected
          (pcase new ('ready t) ('stopped nil) (_ was-ready)))
    (when (memq new '(stopped failed))
      (romacs-jabber-rpc--sync-supervise svc))
    (if (romacs-jabber-rpc--cold-start-exhausted-p
         new (plist-get (romacs-service-status svc) :attempt) was-ready
         romacs-jabber-rpc--cold-start-attempts)
        (romacs-jabber-rpc--abort-cold-start svc)
      (when-let* ((hook (romacs-jabber-rpc--lifecycle-hook old new was-ready)))
        (run-hooks hook)))))

(defun romacs-jabber-rpc--on-event (_svc method params)
  "Run `romacs-jabber-event-functions' for daemon push METHOD with PARAMS."
  (run-hook-with-args 'romacs-jabber-event-functions
                      method
                      (or (romacs-jabber-rpc--from-wire params) (romacs-jabber-rpc-object))))

(defun romacs-jabber-rpc--on-hello (svc _hello done)
  "Gate SVC readiness on `accounts.configure', then call DONE.
With no `romacs-jabber-accounts' the service is ready at once, so queued
requests never race ahead of the daemon's account supervisors."
  (if (null romacs-jabber-accounts)
      (funcall done t)
    (romacs-service-handshake-request
     svc "accounts.configure"
     (romacs-jabber-rpc--wire-params (romacs-jabber-rpc-configure-params))
     (lambda (_result) (funcall done t))
     (lambda (err)
       (let ((msg (romacs-jabber-rpc-error-message err)))
         (message "romacs-jabber configure failed: %s" msg)
         (funcall done nil msg)))
     romacs-jabber-request-timeout)))

(defun romacs-jabber-rpc--register ()
  "Register the romacs-jabber daemon with `romacs-service' and return it."
  (romacs-service-register
   romacs-jabber-rpc--service-name
   :description "XMPP chat daemon (romacs-jabber)"
   :socket-option #'romacs-jabber-rpc-socket-path
   :program "romacs-jabber-daemon"
   :program-option #'romacs-jabber-rpc--program
   ;; `bin/romacs-jabber-daemon' takes no flags: the daemon reads
   ;; `ROMACS_JABBER_SOCKET' or the same default as `romacs-jabber-rpc-socket-path'.
   :args (lambda (_socket) nil)
   :supervise romacs-jabber-service-supervise
   :backoff-min 0.25
   :backoff-max 10.0
   :request-timeout nil
   :on-hello #'romacs-jabber-rpc--on-hello
   :on-event #'romacs-jabber-rpc--on-event
   :on-state #'romacs-jabber-rpc--on-state
   :install-hint romacs-jabber-rpc--install-hint))

(defun romacs-jabber-rpc--sync-supervise (svc)
  "Point SVC at `romacs-jabber-service-supervise' once it is stopped or failed.
`romacs-service-set-supervise' applies it then, so `romacs-service-connect'
and `romacs-service-restart' (as `M-x romacs-services' calls them) use it,
and stops the daemon SVC ran under its old mode; a live connection keeps
its mode until it stops, when `romacs-jabber-rpc--on-state' calls this."
  (if (fboundp 'romacs-service-set-supervise)
      (romacs-service-set-supervise svc romacs-jabber-service-supervise)
    (romacs-jabber-rpc--sync-supervise-in-place svc)))

(defun romacs-jabber-rpc--sync-supervise-in-place (svc)
  "Set SVC's mode in its spec for a Romacs before `romacs-service-set-supervise'.
Only while SVC is stopped or failed; leaving `child' stops its child."
  (let* ((spec (romacs-service-spec svc))
         (old (romacs-service-spec-supervise spec)))
    (when (and (memq (plist-get (romacs-service-status svc) :phase) '(stopped failed))
               (not (eq old romacs-jabber-service-supervise)))
      (setf (romacs-service-spec-supervise spec)
            (romacs-jabber-rpc--valid-supervise romacs-jabber-service-supervise))
      (when-let* ((child (and (eq old 'child) (romacs-service-child-process svc))))
        (setf (romacs-service-child-process svc) nil)
        (when (process-live-p child) (delete-process child))))))

(defun romacs-jabber-rpc--service ()
  "Return the romacs-jabber service, registering it on first use."
  (let ((svc (or (romacs-service-get romacs-jabber-rpc--service-name)
                 (romacs-jabber-rpc--register))))
    (romacs-jabber-rpc--sync-supervise svc)
    svc))

;;; Connection lifecycle & requests

(defun romacs-jabber-rpc-connected-p ()
  "Return non-nil when connected to the daemon and it is ready for requests."
  (when-let* ((svc (romacs-service-get romacs-jabber-rpc--service-name)))
    (romacs-service-connected-p svc)))

(defun romacs-jabber-rpc--connect-failure (status)
  "Return the error message when service STATUS shows a failed connect, else nil."
  (when (eq (plist-get status :phase) 'failed)
    (romacs-jabber-rpc-error-message (plist-get status :last-error))))

(defun romacs-jabber-rpc-connect ()
  "Ensure a non-blocking connection to the `romacs-jabber' daemon is active.
Signal a `user-error' when the daemon cannot be found or started."
  (let ((svc (romacs-jabber-rpc--service)))
    (romacs-service-connect svc)
    (when-let* ((msg (romacs-jabber-rpc--connect-failure (romacs-service-status svc))))
      (user-error "%s" msg))
    svc))

(defun romacs-jabber-rpc-close ()
  "Explicitly close the daemon socket without scheduling auto-reconnect.
Pending and queued requests fail; a session-owned daemon keeps running."
  (when-let* ((svc (romacs-service-get romacs-jabber-rpc--service-name)))
    (romacs-service-close svc)))

(defun romacs-jabber-rpc--caller-error (err)
  "Return service ERR as callers see it.
Decodes daemon errors and names the cause of a cold-start abort."
  (cond ((hash-table-p err) (romacs-jabber-rpc--from-wire err))
        ((and romacs-jabber-rpc--abort-error
              (romacs-jabber-rpc--plist-error-p err)
              (eq (plist-get err :kind) 'closed))
         romacs-jabber-rpc--abort-error)
        (t err)))

(defun romacs-jabber-rpc--settle (sync callback result err)
  "Call CALLBACK with RESULT and ERR, from a timer while SYNC's car is non-nil.
Callers thus never see their callback run before the request call returns."
  (if (car sync)
      (run-at-time 0 nil callback result err)
    (funcall callback result err)))

(defun romacs-jabber-rpc--on-ok (callback sync)
  "Adapt 2-argument CALLBACK to a `romacs-service' success handler.
SYNC is the request's in-call flag for `romacs-jabber-rpc--settle'."
  (when callback
    (lambda (result)
      (romacs-jabber-rpc--settle sync callback (romacs-jabber-rpc--from-wire result) nil))))

(defun romacs-jabber-rpc--on-err (callback sync)
  "Adapt 2-argument CALLBACK to a `romacs-service' error handler.
SYNC is the request's in-call flag for `romacs-jabber-rpc--settle'."
  (when callback
    (lambda (err)
      (romacs-jabber-rpc--settle sync callback nil (romacs-jabber-rpc--caller-error err)))))

(defun romacs-jabber-rpc-request (method &optional params callback)
  "Send async JSON-RPC request METHOD with PARAMS; call CALLBACK with (RESULT ERR).
Requests made before the daemon is ready are queued and connect it.
ERR is a JSON-RPC error hash table or a `romacs-service' error plist;
read it with `romacs-jabber-rpc-error-message' and
`romacs-jabber-rpc-error-kind'.  CALLBACK never runs before this returns.
Return the request id once sent, or nil."
  (let ((sync (list t)))
    (unwind-protect
        (romacs-service-request (romacs-jabber-rpc--service)
                                method
                                (romacs-jabber-rpc--wire-params params)
                                (romacs-jabber-rpc--on-ok callback sync)
                                (romacs-jabber-rpc--on-err callback sync)
                                romacs-jabber-request-timeout)
      (setcar sync nil))))

(provide 'romacs-jabber-rpc)
;;; romacs-jabber-rpc.el ends here
