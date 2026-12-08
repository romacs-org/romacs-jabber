;;; romacs-jabber-rpc.el --- Async NDJSON JSON-RPC client for romacs-jabber  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Author: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Non-blocking AF_UNIX NDJSON JSON-RPC 2.0 client speaking PROTOCOL.md to the
;; Elixir/BEAM `romacs-jabber' service.  Follows CONTRACT.md: discovers a live
;; socket or spawns the daemon detached, never blocks the main VM, and routes
;; push events to Lisp subscribers.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'json)
(require 'auth-source)

(declare-function romacs-agent-rpc-make "romacs-agent-rpc" (process &optional data))
(declare-function romacs-agent-rpc-live-p "romacs-agent-rpc" (rpc))
(declare-function romacs-agent-rpc-lines "romacs-agent-rpc" (rpc frames))
(declare-function romacs-agent-rpc-send "romacs-agent-rpc" (rpc message))
(declare-function romacs-agent-rpc-close "romacs-agent-rpc" (rpc))
(declare-function romacs-layer-notify "romacs-layer" (text &optional kind))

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
  "Hook run with no arguments when the daemon socket drops.")

(defconst romacs-jabber-rpc--retry-interval 0.1
  "Seconds between async socket connect retries while daemon starts.")

(defconst romacs-jabber-rpc--retry-max 150
  "Maximum socket retries (~15s) while waiting for BEAM release boot.")

(defconst romacs-jabber-rpc--max-line (* 1024 1024)
  "Maximum NDJSON frame size in bytes.")

(cl-defstruct (romacs-jabber-rpc--conn (:constructor romacs-jabber-rpc--conn-make) (:copier nil))
  "State of the single non-blocking Unix socket connection to the daemon."
  process rpc ready hello db-path epoch
  (next-id 0)
  (pending (make-hash-table :test #'eql))
  (buffer "")
  queued retry-timer (retry-left 0) spawned)

(defvar romacs-jabber-rpc--conn nil
  "Active `romacs-jabber-rpc--conn' instance, or nil.")

(defvar romacs-jabber-rpc--was-connected nil
  "Non-nil once a connection completed `hello' before a drop.")

(defvar romacs-jabber-rpc--reconnect-timer nil
  "Timer scheduling async daemon reconnect after an unexpected drop.")

(defvar romacs-jabber-rpc--reconnect-delay 0.5
  "Current backoff seconds before attempting reconnect.")

(defvar romacs-jabber-rpc--lib-dir
  (and load-file-name (file-name-directory load-file-name))
  "Directory containing `romacs-jabber-rpc.el' for sibling daemon discovery.")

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
  "Construct a JSON object hash table from alternating string keys and values."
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

(defun romacs-jabber-rpc--parse-line (line)
  "Parse UTF-8 JSON LINE into a hash table, or nil if invalid."
  (let* ((str (if (multibyte-string-p line)
                  line
                (decode-coding-string line 'utf-8)))
         (obj (ignore-errors
                (json-parse-string str
                                   :object-type 'hash-table
                                   :array-type 'list
                                   :null-object nil
                                   :false-object :false))))
    (and (hash-table-p obj) obj)))

(defun romacs-jabber-rpc--encode (obj)
  "Serialize OBJ as a single UTF-8 NDJSON line."
  (concat (json-serialize obj :null-object nil :false-object :false) "\n"))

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

;;; Connection lifecycle

(defun romacs-jabber-rpc-connected-p ()
  "Return non-nil when connected to the daemon and `hello' was received."
  (and romacs-jabber-rpc--conn
       (romacs-jabber-rpc--conn-ready romacs-jabber-rpc--conn)
       (process-live-p (romacs-jabber-rpc--conn-process romacs-jabber-rpc--conn))))

(defun romacs-jabber-rpc--fail-callbacks (callbacks err)
  "Invoke each function in CALLBACKS with nil and ERR."
  (dolist (cb callbacks)
    (when (functionp cb)
      (ignore-errors (funcall cb nil err)))))

(defun romacs-jabber-rpc--teardown (conn &optional err)
  "Close CONN's socket, cancel retries, and fail pending callbacks with ERR."
  (when-let* ((timer (romacs-jabber-rpc--conn-retry-timer conn)))
    (cancel-timer timer)
    (setf (romacs-jabber-rpc--conn-retry-timer conn) nil))
  (let ((queued (mapcar #'caddr (nreverse (romacs-jabber-rpc--conn-queued conn))))
        (pending (hash-table-values (romacs-jabber-rpc--conn-pending conn))))
    (setf (romacs-jabber-rpc--conn-queued conn) nil)
    (clrhash (romacs-jabber-rpc--conn-pending conn))
    (cond
     ((romacs-jabber-rpc--conn-rpc conn)
      (romacs-agent-rpc-close (romacs-jabber-rpc--conn-rpc conn)))
     ((process-live-p (romacs-jabber-rpc--conn-process conn))
      (delete-process (romacs-jabber-rpc--conn-process conn))))
    (romacs-jabber-rpc--fail-callbacks
     (append pending queued)
     (or err (romacs-jabber-rpc--error "disconnected" "Jabber daemon disconnected")))))

(defun romacs-jabber-rpc-close ()
  "Explicitly close the daemon socket without scheduling auto-reconnect."
  (when romacs-jabber-rpc--reconnect-timer
    (cancel-timer romacs-jabber-rpc--reconnect-timer)
    (setq romacs-jabber-rpc--reconnect-timer nil))
  (setq romacs-jabber-rpc--was-connected nil
        romacs-jabber-rpc--reconnect-delay 0.5)
  (when-let* ((conn romacs-jabber-rpc--conn))
    (setq romacs-jabber-rpc--conn nil)
    (romacs-jabber-rpc--teardown conn)))

(defun romacs-jabber-rpc--spawn-daemon ()
  "Start `romacs-jabber-daemon' detached without blocking the command loop."
  (if-let* ((program (romacs-jabber-rpc--program)))
      (let ((cmd (if (executable-find "setsid")
                     (list "setsid" "--fork" program)
                   (list program))))
        (ignore-errors
          (make-process :name "romacs-jabber-daemon"
                        :command cmd
                        :connection-type 'pipe
                        :noquery t
                        :buffer nil
                        :sentinel #'ignore))
        t)
    nil))

(defun romacs-jabber-rpc--try-socket (conn)
  "Try opening the local Unix socket for CONN; return non-nil on success."
  (let ((socket (romacs-jabber-rpc-socket-path)))
    (condition-case nil
        (let* ((use-agent-rpc (and (require 'romacs-agent-rpc nil t)
                                   (fboundp 'romacs-agent-rpc-make)))
               (proc (make-network-process
                      :name "romacs-jabber-rpc"
                      :family 'local
                      :service socket
                      :noquery t
                      :coding 'no-conversion
                      :filter #'romacs-jabber-rpc--filter
                      :sentinel #'romacs-jabber-rpc--sentinel)))
          (process-put proc 'romacs-jabber-conn conn)
          (setf (romacs-jabber-rpc--conn-process conn) proc)
          (when use-agent-rpc
            (setf (romacs-jabber-rpc--conn-rpc conn) (romacs-agent-rpc-make proc conn)))
          t)
      (error nil))))

(defun romacs-jabber-rpc--retry-connect ()
  "Async timer callback retrying socket connection while daemon boots."
  (when-let* ((conn romacs-jabber-rpc--conn))
    (setf (romacs-jabber-rpc--conn-retry-timer conn) nil)
    (cond
     ((romacs-jabber-rpc--try-socket conn) nil)
     ((> (romacs-jabber-rpc--conn-retry-left conn) 0)
      (cl-decf (romacs-jabber-rpc--conn-retry-left conn))
      (setf (romacs-jabber-rpc--conn-retry-timer conn)
            (run-at-time romacs-jabber-rpc--retry-interval nil
                         #'romacs-jabber-rpc--retry-connect)))
     (t
      (let ((queued (mapcar #'caddr (nreverse (romacs-jabber-rpc--conn-queued conn)))))
        (setf (romacs-jabber-rpc--conn-queued conn) nil)
        (setq romacs-jabber-rpc--conn nil)
        (romacs-jabber-rpc--fail-callbacks
         queued
         (romacs-jabber-rpc--error
          "unavailable"
          "romacs-jabber daemon did not answer; run `make build' in romacs-jabber")))))))

(defun romacs-jabber-rpc-error-message (err)
  "Extract a human-readable message string from RPC error ERR of any type."
  (cond
   ((hash-table-p err) (format "%s" (or (gethash "message" err) (gethash "code" err) err)))
   ((stringp err) err)
   (t (format "%s" err))))

(defun romacs-jabber-rpc-error-kind (err)
  "Return the daemon error kind string from RPC error ERR, or nil."
  (when (hash-table-p err)
    (let ((data (gethash "data" err)))
      (and (hash-table-p data) (gethash "kind" data)))))

(defun romacs-jabber-rpc-connect ()
  "Ensure a non-blocking connection to the `romacs-jabber' daemon is active."
  (if (and romacs-jabber-rpc--conn
           (or (and (romacs-jabber-rpc--conn-process romacs-jabber-rpc--conn)
                    (process-live-p (romacs-jabber-rpc--conn-process romacs-jabber-rpc--conn)))
               (romacs-jabber-rpc--conn-retry-timer romacs-jabber-rpc--conn)))
      romacs-jabber-rpc--conn
    (let ((conn (romacs-jabber-rpc--conn-make)))
      (setq romacs-jabber-rpc--conn conn)
      (unless (romacs-jabber-rpc--try-socket conn)
        (unless (romacs-jabber-rpc--spawn-daemon)
          (setq romacs-jabber-rpc--conn nil)
          (user-error "romacs-jabber-daemon not found; set `romacs-jabber-program' or run `make build'"))
        (setf (romacs-jabber-rpc--conn-spawned conn) t
              (romacs-jabber-rpc--conn-retry-left conn) romacs-jabber-rpc--retry-max
              (romacs-jabber-rpc--conn-retry-timer conn)
              (run-at-time romacs-jabber-rpc--retry-interval nil
                           #'romacs-jabber-rpc--retry-connect)))
      conn)))

(defun romacs-jabber-rpc--write (conn obj)
  "Write JSON object OBJ to CONN without blocking."
  (if-let* ((rpc (romacs-jabber-rpc--conn-rpc conn)))
      (romacs-agent-rpc-send rpc obj)
    (let ((proc (romacs-jabber-rpc--conn-process conn)))
      (when (process-live-p proc)
        (process-send-string proc (encode-coding-string (romacs-jabber-rpc--encode obj) 'utf-8))))))

(defun romacs-jabber-rpc--dispatch (conn method params callback)
  "Send JSON-RPC request METHOD with PARAMS on CONN and record CALLBACK."
  (let ((id (cl-incf (romacs-jabber-rpc--conn-next-id conn))))
    (when callback
      (puthash id callback (romacs-jabber-rpc--conn-pending conn)))
    (romacs-jabber-rpc--write
     conn
     (romacs-jabber-rpc-object
      "jsonrpc" "2.0"
      "id" id
      "method" method
      "params" (or params (romacs-jabber-rpc-object))))
    id))

(defun romacs-jabber-rpc-request (method &optional params callback)
  "Send async JSON-RPC request METHOD with PARAMS; call CALLBACK with (RESULT ERR)."
  (let ((conn (romacs-jabber-rpc-connect)))
    (if (romacs-jabber-rpc-connected-p)
        (romacs-jabber-rpc--dispatch conn method params callback)
      (push (list method params callback) (romacs-jabber-rpc--conn-queued conn))
      nil)))

(defun romacs-jabber-rpc--flush-queued (conn reconnected)
  "Mark CONN ready, flush all queued RPC requests, and run reconnect hooks."
  (setf (romacs-jabber-rpc--conn-ready conn) t)
  (let ((queued (nreverse (romacs-jabber-rpc--conn-queued conn))))
    (setf (romacs-jabber-rpc--conn-queued conn) nil)
    (dolist (req queued)
      (romacs-jabber-rpc--dispatch conn (nth 0 req) (nth 1 req) (nth 2 req))))
  (when reconnected
    (run-hooks 'romacs-jabber-reconnect-functions)))

(defun romacs-jabber-rpc--handle-hello (conn msg)
  "Complete handshake on CONN from HELLO message MSG and flush queued requests."
  (let ((reconnected romacs-jabber-rpc--was-connected))
    (setf (romacs-jabber-rpc--conn-hello conn) msg
          (romacs-jabber-rpc--conn-db-path conn) (gethash "db" msg)
          (romacs-jabber-rpc--conn-epoch conn) (gethash "epoch" msg))
    ;; Gate queued requests on `accounts.configure' completion so cold-start
    ;; calls never race ahead of account supervisor startup.
    (if romacs-jabber-accounts
        (romacs-jabber-rpc--dispatch
         conn "accounts.configure" (romacs-jabber-rpc-configure-params)
         (lambda (_res err)
           (if err
               (progn
                 (message "romacs-jabber configure failed: %s" (romacs-jabber-rpc-error-message err))
                 (when (eq conn romacs-jabber-rpc--conn)
                   (setq romacs-jabber-rpc--conn nil))
                 (romacs-jabber-rpc--teardown conn err))
             (setq romacs-jabber-rpc--was-connected t
                   romacs-jabber-rpc--reconnect-delay 0.5)
             (romacs-jabber-rpc--flush-queued conn reconnected))))
      (setq romacs-jabber-rpc--was-connected t
            romacs-jabber-rpc--reconnect-delay 0.5)
      (romacs-jabber-rpc--flush-queued conn reconnected))))

(defun romacs-jabber-rpc--receive (conn msg)
  "Route parsed JSON hash table MSG received on CONN."
  (let ((id (gethash "id" msg))
        (method (gethash "method" msg)))
    (cond
     ((gethash "hello" msg)
      (romacs-jabber-rpc--handle-hello conn msg))
     ((integerp id)
      (when-let* ((cb (gethash id (romacs-jabber-rpc--conn-pending conn))))
        (remhash id (romacs-jabber-rpc--conn-pending conn))
        (funcall cb (gethash "result" msg) (gethash "error" msg))))
     ((stringp method)
      (run-hook-with-args 'romacs-jabber-event-functions
                          method
                          (or (gethash "params" msg) (romacs-jabber-rpc-object)))))))

(defun romacs-jabber-rpc--extract-lines (conn chunk)
  "Extract complete NDJSON lines from CHUNK on CONN, returning list or `over'."
  (if-let* ((rpc (romacs-jabber-rpc--conn-rpc conn)))
      (romacs-agent-rpc-lines rpc chunk)
    (let* ((combined (concat (romacs-jabber-rpc--conn-buffer conn) chunk))
           (parts (split-string combined "\n"))
           (tail (car (last parts)))
           (complete (butlast parts)))
      (if (> (string-bytes tail) romacs-jabber-rpc--max-line)
          'over
        (setf (romacs-jabber-rpc--conn-buffer conn) tail)
        (cl-remove-if #'string-empty-p complete)))))

(defun romacs-jabber-rpc--drop (conn)
  "Handle an unexpected disconnect on CONN and schedule backoff reconnect."
  (when (eq conn romacs-jabber-rpc--conn)
    (setq romacs-jabber-rpc--conn nil)
    (romacs-jabber-rpc--teardown conn)
    (run-hooks 'romacs-jabber-disconnect-functions)
    (when (and romacs-jabber-rpc--was-connected (not romacs-jabber-rpc--reconnect-timer))
      (let ((delay romacs-jabber-rpc--reconnect-delay))
        (setq romacs-jabber-rpc--reconnect-delay (min 10.0 (* 2.0 delay))
              romacs-jabber-rpc--reconnect-timer
              (run-at-time delay nil #'romacs-jabber-rpc--do-reconnect))))))

(defun romacs-jabber-rpc--do-reconnect ()
  "Reconnect timer callback."
  (setq romacs-jabber-rpc--reconnect-timer nil)
  (unless (romacs-jabber-rpc-connected-p)
    (ignore-errors (romacs-jabber-rpc-connect))))

(defun romacs-jabber-rpc--filter (process chunk)
  "Process filter for `romacs-jabber-rpc' socket PROCESS receiving CHUNK."
  (when-let* ((conn (process-get process 'romacs-jabber-conn)))
    (let ((lines (romacs-jabber-rpc--extract-lines conn chunk)))
      (if (eq lines 'over)
          (romacs-jabber-rpc--drop conn)
        (dolist (line lines)
          (when-let* ((msg (romacs-jabber-rpc--parse-line line)))
            (romacs-jabber-rpc--receive conn msg)))))))

(defun romacs-jabber-rpc--sentinel (process _event)
  "Process sentinel for `romacs-jabber-rpc' socket PROCESS."
  (unless (process-live-p process)
    (when-let* ((conn (process-get process 'romacs-jabber-conn)))
      (romacs-jabber-rpc--drop conn))))

(provide 'romacs-jabber-rpc)
;;; romacs-jabber-rpc.el ends here
